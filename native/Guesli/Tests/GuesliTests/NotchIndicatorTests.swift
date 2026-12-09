import Foundation
import Testing
import SwiftUI
@testable import GuesliApp

// Ported from Muesli-HQ/muesli's notch tests (Quill, computer use, transcript and
// dictation-overlap cases dropped with those features).
@Suite("Notch indicator", .guesliHermeticSupport)
struct NotchIndicatorTests {
    @MainActor
    private func makeNotch(isPanelOnScreen: @escaping @MainActor (NSPanel) async -> Bool = { _ in true }) -> NotchIndicatorController {
        NotchIndicatorController(resolveGeometry: { screen in
            NotchIndicatorGeometry(cutout: CGRect(x: screen.frame.midX - 90,
                y: screen.frame.maxY - 32, width: 180, height: 32), wingWidth: 110)
        }, isPanelOnScreen: isPanelOnScreen)
    }

    @MainActor
    private func makeIndicator() -> (FloatingIndicatorController, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return (FloatingIndicatorController(configStore: ConfigStore(supportURL: directory)), directory)
    }

    @Test("Notch recovers an off-screen panel once, then falls back")
    @MainActor
    func recordingRecovery() async throws {
        let screen = try #require(NSScreen.main)
        for recovers in [true, false] {
            var checks = 0
            var firstPanel: NSPanel?
            var fellBack = false
            let notch = makeNotch(isPanelOnScreen: { panel in
                defer { checks += 1 }
                guard let firstPanel else { firstPanel = panel; return false }
                #expect(panel !== firstPanel)
                return recovers
            })
            notch.onRecordingPanelUnavailable = { fellBack = true }
            defer { notch.hide() }
            #expect(notch.show(on: screen, title: "Listening", detail: "", recording: true,
                paused: false, meeting: false, handsFree: true, active: true, icon: NSImage(), accent: .systemBlue))
            for _ in 0..<100 where checks < 2 { try await Task.sleep(for: .milliseconds(20)) }
            #expect(checks == 2)
            #expect(fellBack == !recovers)
        }
    }

    @Test("Hiding the notch retires a pending recovery")
    @MainActor
    func recoveryAfterStop() async throws {
        let screen = try #require(NSScreen.main)
        var verified = false
        var fellBack = false
        let notch = makeNotch(isPanelOnScreen: { _ in verified = true; return false })
        notch.onRecordingPanelUnavailable = { fellBack = true }
        defer { notch.hide() }
        #expect(notch.show(on: screen, title: "Listening", detail: "", recording: true,
            paused: false, meeting: false, handsFree: true, active: true, icon: NSImage(), accent: .systemBlue))
        notch.hide()
        try await Task.sleep(for: .milliseconds(400))
        #expect(!verified)
        #expect(!fellBack)
        #expect(!notch.isVisible)
    }

    @Test("Notch can recreate its content across repeated sessions")
    @MainActor
    func repeatedPresentation() throws {
        let screen = try #require(NSScreen.main)
        let notch = makeNotch()
        defer { notch.hide() }
        for _ in 0..<10 {
            #expect(notch.show(on: screen, title: "Listening", detail: "", recording: true,
                paused: false, meeting: false, handsFree: false, active: true, icon: NSImage(), accent: .systemBlue))
            #expect(notch.isVisible)
            #expect(notch.screenFrame?.height == 32)
            notch.hide()
            #expect(!notch.isVisible)
        }
    }

    @Test("Idle notch stays hidden but still owns presentation")
    @MainActor
    func idleIsHidden() throws {
        let screen = try #require(NSScreen.main)
        let notch = makeNotch()
        defer { notch.hide() }
        #expect(notch.show(on: screen, title: "GooseLee", detail: "", recording: false,
            paused: false, meeting: false, handsFree: false, active: false, icon: NSImage(), accent: .systemBlue))
        #expect(!notch.isVisible)
    }

    @Test("Status keeps its message across placement refresh and expires on its own deadline")
    @MainActor
    func statusPlacement() throws {
        let screen = try #require(NSScreen.main)
        let notch = makeNotch()
        defer { notch.hide() }
        #expect(notch.showStatus(on: screen, kind: .loading, message: "Preparing",
            icon: NSImage(), accent: .systemBlue))
        #expect(notch.refreshStatusPlacement(on: screen))
        #expect(notch.status == .loading)
        #expect(notch.statusMessage == "Preparing")
        #expect(notch.outcome == nil)
        #expect(notch.showStatus(on: screen, kind: .warning, message: "Mic busy",
            icon: NSImage(), accent: .systemBlue, duration: 2))
        #expect(notch.outcome == .needsInput)
        let deadline = try #require(notch.statusDismissAt)
        #expect(notch.refreshStatusPlacement(on: screen))
        #expect(notch.statusDismissAt == deadline)
        notch.hide()
        #expect(!notch.refreshStatusPlacement(on: screen))
    }

    @MainActor
    @Test("Notch cancel routes dictation to cancellation and meetings to discard, never finish")
    func cancellationRouting() {
        let (indicator, directory) = makeIndicator()
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var config = AppConfig()
        config.showFloatingIndicator = false
        var cancellations = 0
        var finishes = 0
        var discards = 0
        indicator.onCancelToggleDictation = { cancellations += 1 }
        indicator.onStopToggleDictation = { finishes += 1 }
        indicator.onDiscardMeeting = { discards += 1 }
        indicator.cancelNotchActivity()
        #expect(cancellations == 0)
        for state: DictationState in [.preparing, .recording, .transcribing] {
            indicator.setState(state, config: config)
            indicator.cancelNotchActivity()
        }
        #expect(cancellations == 3)
        indicator.setMeetingRecording(true, config: config)
        indicator.cancelNotchActivity()
        indicator.setMeetingRecordingPaused(true, config: config)
        indicator.cancelNotchActivity()
        #expect(discards == 2)
        #expect(cancellations == 3 && finishes == 0)
    }

    @MainActor
    @Test("Switching to Notch mid-recording applies even when the pill is hidden at rest")
    func styleSwitchWhileRecording() throws {
        _ = try #require(NSScreen.main)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ConfigStore(supportURL: directory)
        let notch = makeNotch()
        let indicator = FloatingIndicatorController(configStore: store, notchIndicator: notch)
        defer { indicator.close(); try? FileManager.default.removeItem(at: directory) }
        var config = AppConfig()
        config.showFloatingIndicator = false
        store.save(config)
        indicator.setState(.recording, config: config)
        #expect(!notch.isVisible)
        config.selectRecordingIndicatorStyle(.notch)
        store.save(config)
        indicator.powerProvider = { -10 }
        indicator.closeIfIdle()
        #expect(notch.isVisible)
        #expect(notch.powerProvider?() == -10)
        indicator.setState(.idle, config: config)
        #expect(notch.powerProvider?() == -160)
    }

    @Test("Compositor sweep offsets its endpoints to preserve a visible segment")
    func compositorSweepTiming() throws {
        let start = NotchCompletionTiming.sweep(keyPath: "strokeStart")
        let end = NotchCompletionTiming.sweep(keyPath: "strokeEnd")
        #expect(start.duration == 0.65)
        #expect(end.duration == 0.65)
        #expect(start.calculationMode == .linear)
        let startTimes = try #require(start.keyTimes)
        let endTimes = try #require(end.keyTimes)
        #expect(abs(startTimes[1].doubleValue - 0.35 / 1.35) < 0.0001)
        #expect(abs(endTimes[1].doubleValue - 1 / 1.35) < 0.0001)
        #expect((start.values as? [Int]) == [0, 0, 1])
        #expect((end.values as? [Int]) == [0, 1, 1])
    }

    @Test("Completion sweep draws visible pixels throughout interpolated animation", arguments: [0.1, 0.25, 0.5, 0.75, 0.9])
    func completionSweep(fraction: Double) throws {
        var shape = NotchCompletionOutline(progress: 0)
        shape.animatableData += (NotchCompletionOutline(progress: 1.35).animatableData - shape.animatableData) * fraction
        let bounds = CGRect(x: 0, y: 0, width: 412, height: 32)
        let path = shape.path(in: bounds)
        #expect(!path.isEmpty)
        #expect(bounds.contains(path.boundingRect))
        let context = try #require(CGContext(data: nil, width: 824, height: 64,
            bitsPerComponent: 8, bytesPerRow: 824 * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: 2, y: 2)
        context.setStrokeColor(CGColor(red: 1, green: 0.5, blue: 0, alpha: 1))
        context.setLineWidth(2)
        context.addPath(path.cgPath)
        context.strokePath()
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        let visiblePixels = (0..<(824 * 64)).filter { pixels[$0 * 4 + 3] > 0 }.count
        #expect(visiblePixels > 100)
    }

    @Test("Reduced motion completion uses a stationary full outline")
    func reducedMotionCompletion() {
        let bounds = CGRect(x: 0, y: 0, width: 412, height: 32)
        let start = NotchCompletionOutline(progress: 0, reduceMotion: true).path(in: bounds)
        let end = NotchCompletionOutline(progress: 1.35, reduceMotion: true).path(in: bounds)
        #expect(!start.isEmpty)
        #expect(start == end)
        #expect(bounds.contains(start.boundingRect))
    }

    @Test("Standing waveform keeps the capsule envelope and smoothing")
    func waveformDynamics() {
        let expected: [CGFloat] = [0.6, 0.85, 1, 0.85, 0.6]
        for index in expected.indices {
            #expect(abs(IndicatorWaveformDynamics.standingWeight(index: index, count: 5) - expected[index]) < 0.0001)
        }
        #expect(IndicatorWaveformDynamics.standingWeight(index: 7, count: 15) == 1)
        #expect(IndicatorWaveformDynamics.smooth(1, previous: 0) == 0.48)
        #expect(IndicatorWaveformDynamics.smooth(0, previous: 1) == 0.52)
    }

    @Test("Waveform gates silence and keeps background noise understated")
    func waveformNoiseFloor() {
        for db: Float in [-160, -70, -50, -.infinity, .infinity, .nan] {
            #expect(NotchWaveformLevel.amplitude(decibels: db) == 0)
        }
        #expect(NotchWaveformLevel.amplitude(decibels: -40) < 0.12)
        #expect(NotchWaveformLevel.amplitude(decibels: -30) > 0.4)
        #expect(NotchWaveformLevel.amplitude(decibels: -20) == 1)
        #expect(NotchWaveformLevel.amplitude(decibels: 0) == 1)
    }

    @Test("Standing bars retain capsule dimensions with five or seven bars", arguments: [5, 7])
    func standingBarGeometry(count: Int) {
        let bounds = CGRect(x: 0, y: 0, width: 58, height: 20)
        let first = IndicatorWaveformDynamics.standingBarFrame(index: 0, count: count, amplitude: 0, bounds: bounds)
        let last = IndicatorWaveformDynamics.standingBarFrame(index: count - 1, count: count, amplitude: 1, bounds: bounds)
        #expect(first.width == 3)
        #expect(first.height == 3)
        #expect(last.height == 14)
        #expect(last.maxX - first.minX == CGFloat(count * 6 - 3))
        #expect((first.minX + last.maxX) / 2 == bounds.midX)
    }

    @Test("Seven standing bars stay inside narrow containers", arguments: [CGFloat(0), 1, 16, 27, 39, 42, 58])
    func constrainedStandingBars(width: CGFloat) {
        let bounds = CGRect(x: 10, y: 4, width: width, height: 20)
        for index in 0..<7 {
            let frame = IndicatorWaveformDynamics.standingBarFrame(index: index, count: 7, amplitude: 1, bounds: bounds)
            #expect(frame.minX >= bounds.minX - 0.0001)
            #expect(frame.maxX <= bounds.maxX + 0.0001)
            #expect(frame.minY >= bounds.minY)
            #expect(frame.maxY <= bounds.maxY)
        }
    }

    @Test("Notch is hidden until activity and has no idle hold")
    func activityTimeout() {
        var visibility = NotchActivityVisibility()
        let start = Date(timeIntervalSince1970: 100)
        let initiallyVisible = visibility.update(active: false, now: start)
        #expect(!initiallyVisible)
        let activeVisible = visibility.update(active: true, now: start)
        #expect(activeVisible)
        let ongoingVisible = visibility.update(active: true, now: start.addingTimeInterval(30))
        #expect(ongoingVisible)
        let justFinishedVisible = visibility.update(active: false, now: start.addingTimeInterval(31))
        #expect(justFinishedVisible)
        #expect(visibility.dismissAt == start.addingTimeInterval(31))
        let atDeadlineVisible = visibility.update(active: false, now: start.addingTimeInterval(31))
        #expect(!atDeadlineVisible)
        let restartedVisible = visibility.update(active: true, now: start.addingTimeInterval(37))
        #expect(restartedVisible)
        #expect(visibility.dismissAt == nil)
    }


    @Test("Successful completion stays visible only for the outline animation")
    func completionLifetime() {
        var visibility = NotchActivityVisibility()
        let now = Date(timeIntervalSince1970: 100)
        _ = visibility.update(active: true, now: now)
        visibility.complete(now: now)
        #expect(visibility.dismissAt == nil)
        _ = visibility.update(active: false, now: now)
        visibility.complete(now: now)
        let duringPulse = visibility.update(active: false, now: now.addingTimeInterval(0.4))
        #expect(duringPulse)
        let afterPulse = visibility.update(active: false, now: now.addingTimeInterval(NotchCompletionTiming.duration))
        #expect(!afterPulse)
    }

    @Test("External presentation is centered without a camera gap", arguments: [CGPoint.zero, CGPoint(x: -1920, y: 450)], [0.0, 24.0, 32.0])
    func externalGeometry(origin: CGPoint, menuHeight: Double) {
        let screen = CGRect(origin: origin, size: CGSize(width: 1920, height: 1080))
        let visible = CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: screen.height - menuHeight)
        let geometry = NotchIndicatorGeometry.presentation(screen: screen, visibleFrame: visible,
            topInset: 0, left: nil, right: nil)
        #expect(geometry.cutout.width == 0)
        #expect(geometry.frame().midX == screen.midX)
        #expect(geometry.frame().maxY == screen.maxY)
        #expect(geometry.frame().width == 220)
        #expect(geometry.frame().height >= 28)
        #expect(screen.contains(geometry.frame()))
    }

    @Test("No notch is inferred from processor or menu bar height")
    func unsupportedDisplay() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        #expect(NotchIndicatorGeometry.resolve(screen: screen, topInset: 0, left: nil, right: nil) == nil)
        #expect(NotchIndicatorGeometry.resolve(screen: screen, topInset: 32, left: nil, right: nil) == nil)
    }

    @Test("Camera stays aligned while the right edge leaves menu-bar clearance", arguments: [CGPoint.zero, CGPoint(x: -1800, y: 300)])
    func geometry(origin: CGPoint) throws {
        let screen = CGRect(origin: origin, size: CGSize(width: 1512, height: 982))
        let left = CGRect(x: screen.minX, y: screen.maxY - 32, width: 660, height: 32)
        let right = CGRect(x: screen.minX + 852, y: screen.maxY - 32, width: 660, height: 32)
        let geometry = try #require(NotchIndicatorGeometry.resolve(screen: screen, topInset: 32, left: left, right: right))
        #expect(geometry.cutout.width == 192)
        #expect(geometry.frame().maxY == screen.maxY)
        #expect(geometry.frame().height == 32)
        #expect(screen.contains(geometry.frame()))
        #expect(geometry.frame().midX == geometry.cutout.midX)
        let mic = CGRect(x: right.minX + 34, y: screen.maxY - 33, width: 56, height: 33)
        let compact = geometry.clearingMenuBar([mic]).frame()
        #expect(compact.minX == geometry.frame().minX)
        #expect(geometry.clearingMenuBar([mic]).hasRoomForRecordingControls)
        #expect(!geometry.clearingMenuBar([mic.offsetBy(dx: -33, dy: 0)]).hasRoomForRecordingControls)
        #expect(compact.maxX == mic.minX)
        #expect(!compact.intersects(mic))
        #expect(geometry.clearingMenuBar([mic]).cutout == geometry.cutout)
        #expect(geometry.clearingMenuBar([mic.offsetBy(dx: 100, dy: 0)]) == geometry)
    }

    @Test("Overlapping auxiliary areas cannot create a notch")
    func malformedGeometry() {
        #expect(NotchIndicatorGeometry.resolve(screen: CGRect(x: 0, y: 0, width: 1440, height: 900),
            topInset: 32, left: CGRect(x: 0, y: 868, width: 800, height: 32),
            right: CGRect(x: 700, y: 868, width: 740, height: 32)) == nil)
    }

    @Test("Indicator palette respects custom accents and keeps neutral visible")
    func palette() {
        let color = RecordingIndicatorPalette.accent(hex: "#336699")
        #expect(abs(color.redComponent - 0.2) < 0.001)
        #expect(abs(color.greenComponent - 0.4) < 0.001)
        #expect(abs(color.blueComponent - 0.6) < 0.001)
        #expect(RecordingIndicatorPalette.accent(hex: "1e1e2e") == RecordingIndicatorPalette.accent(hex: "invalid"))
    }

    @Test("Switching through Notch restores the previous pill position across reload")
    func styleRoundTrip() throws {
        var config = AppConfig()
        #expect(config.recordingIndicatorStyle == .classic)
        config.indicatorAnchor = .dockEnd
        config.selectRecordingIndicatorStyle(.notch)
        config.selectRecordingIndicatorStyle(.notch)
        #expect(config.recordingIndicatorStyle == .notch)
        var decoded = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
        #expect(decoded.indicatorAnchor == .notch)
        decoded.selectRecordingIndicatorStyle(.classic)
        #expect(decoded.indicatorAnchor == .dockEnd)
    }

    @Test("Notch without a saved position returns to the default pill position")
    func notchWithoutSavedPosition() {
        var config = AppConfig()
        config.indicatorAnchor = .notch
        config.selectRecordingIndicatorStyle(.classic)
        #expect(config.indicatorAnchor == .midTrailing)
    }
}
