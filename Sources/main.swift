import AppKit
import Combine
import Darwin
import Foundation
import IOKit.pwr_mgt
import LocalAuthentication
import ServiceManagement
import SwiftUI

enum DurationScale {
    static let finalStep = 17

    static func minutes(forStep step: Int) -> Int {
        step >= finalStep ? 510 : max(0, step) * 30
    }

    static func step(forMinutes minutes: Double) -> Int {
        minutes >= 510 ? finalStep : min(16, max(0, Int(round(minutes / 30))))
    }
}

enum AwakeMode: String, CaseIterable {
    case visible
    case agentLock
    case appleLock

    var title: String {
        switch self {
        case .visible: return "Stay Visible"
        case .agentLock: return "Agent Lock"
        case .appleLock: return "Apple Lock"
        }
    }

    var icon: String {
        switch self {
        case .visible: return "rectangle.on.rectangle"
        case .agentLock: return "eye.slash.fill"
        case .appleLock: return "lock.fill"
        }
    }
}

struct AgentSession: Identifiable, Equatable {
    let pid: Int
    let name: String
    let project: String
    let runtime: String
    let isBusy: Bool
    let processCount: Int

    var id: Int { pid }
    var status: String { isBusy ? "BUSY SIGNAL" : "DETECTED" }
    var symbol: String { name == "Claude Code" ? "sparkles" : "terminal.fill" }
    var tint: Color { name == "Claude Code" ? Color.orange : Color(red: 0.40, green: 0.72, blue: 1) }
}

final class AwakeController: ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var sessionLabel = "Mac can sleep normally"
    @Published private(set) var remainingLabel = "Choose how long to keep it awake"
    @Published private(set) var agentSessions: [AgentSession] = []
    @Published private(set) var activeMode = AwakeMode.visible

    var onStateChange: (() -> Void)?
    var onStatusRefresh: (() -> Void)?
    var onAgentLockRequested: (() -> Void)?
    var onSessionExpired: (() -> Void)?

    private var assertionID = IOPMAssertionID(0)
    private var endDate: Date?
    private var timer: Timer?
    private var agentTimer: Timer?
    private var isScanningAgents = false

    func startAgentMonitoring() {
        scanAgents()
        agentTimer?.invalidate()
        agentTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.scanAgents()
        }
    }

    func start(minutes: Int? = nil, mode: AwakeMode = .visible) {
        guard acquireAssertion() else { return }

        timer?.invalidate()
        activeMode = mode
        if let minutes {
            endDate = Date().addingTimeInterval(TimeInterval(minutes * 60))
            sessionLabel = "Mac will stay awake"
            updateRemaining()
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                self?.updateRemaining()
            }
        } else {
            endDate = nil
            sessionLabel = "Mac will stay awake"
            remainingLabel = "Until you stop it"
        }
        publishChange()
    }

    func stop() {
        endSession(expired: false)
    }

    private func endSession(expired: Bool) {
        timer?.invalidate()
        timer = nil
        endDate = nil
        if isActive {
            IOPMAssertionRelease(assertionID)
            assertionID = IOPMAssertionID(0)
        }
        isActive = false
        sessionLabel = "Mac can sleep normally"
        remainingLabel = "Choose how long to keep it awake"
        publishChange()
        if expired { onSessionExpired?() }
    }

    func agentLock(minutes: Int? = nil) {
        start(minutes: minutes, mode: .agentLock)
        guard isActive else { return }
        onAgentLockRequested?()
    }

    func appleLock(minutes: Int? = nil) {
        start(minutes: minutes, mode: .appleLock)
        guard isActive else { return }
        activateAppleLockScreen()
    }

    func showAgentLockPreservingSession() {
        if !isActive { start(mode: .agentLock) }
        guard isActive else { return }
        activeMode = .agentLock
        publishChange()
        onAgentLockRequested?()
    }

    func useAppleLockPreservingSession() {
        if !isActive { start(mode: .appleLock) }
        guard isActive else { return }
        activeMode = .appleLock
        publishChange()
        activateAppleLockScreen()
    }

    func lockScreenNow() {
        activateAppleLockScreen()
    }

    private func activateAppleLockScreen() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            process.arguments = ["displaysleepnow"]
            try? process.run()
        }
    }

    func openLockSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Lock-Screen-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }

    func tearDown() {
        timer?.invalidate()
        timer = nil
        agentTimer?.invalidate()
        agentTimer = nil
        endDate = nil
        if isActive {
            IOPMAssertionRelease(assertionID)
            assertionID = IOPMAssertionID(0)
        }
        isActive = false
    }

    private func scanAgents() {
        guard !isScanningAgents else { return }
        isScanningAgents = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var sessions: [AgentSession] = []
            autoreleasepool {
                sessions = Self.readAgentProcesses()
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if self.agentSessions != sessions {
                    self.agentSessions = sessions
                    self.onStatusRefresh?()
                }
                self.isScanningAgents = false
            }
        }
    }

    private static func readAgentProcesses() -> [AgentSession] {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,etime=,%cpu=,command="]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return []
        }

        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        var grouped: [String: AgentSession] = [:]

        for line in text.split(separator: "\n") {
            let fields = line.split(maxSplits: 3, whereSeparator: { $0.isWhitespace })
            guard fields.count == 4,
                  let pid = Int(fields[0]),
                  let cpu = Double(fields[2]) else { continue }
            let command = String(fields[3])
            guard let name = agentName(for: command) else { continue }
            // Keep agent discovery read-only and bounded. Running one `lsof`
            // process per matching PID can launch dozens of subprocesses during
            // a scan and has been observed hanging while the app is active.
            let project = "Local session"
            let key = "\(name)|\(project)"
            let candidate = AgentSession(
                pid: pid,
                name: name,
                project: project,
                runtime: friendlyRuntime(String(fields[1])),
                isBusy: cpu >= 1.0,
                processCount: 1
            )
            if let existing = grouped[key] {
                grouped[key] = AgentSession(
                    pid: existing.pid,
                    name: existing.name,
                    project: existing.project,
                    runtime: existing.runtime,
                    isBusy: existing.isBusy || candidate.isBusy,
                    processCount: existing.processCount + 1
                )
            } else {
                grouped[key] = candidate
            }
        }
        let sessions = Array(grouped.values)
        return sessions.sorted { lhs, rhs in
            if lhs.isBusy != rhs.isBusy { return lhs.isBusy && !rhs.isBusy }
            return lhs.name < rhs.name
        }
    }

    static func agentName(for command: String) -> String? {
        let executable = command.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
        // Case matters: the command line tools are "claude" and "codex", while
        // "Claude" and "Codex" are the desktop apps and their helper processes.
        let basename = URL(fileURLWithPath: executable).lastPathComponent
        if basename == "claude" { return "Claude Code" }
        if basename == "codex" { return "Codex" }

        // npm/global installs often launch through node with the CLI path as the next argument.
        let leadingArguments = command.split(whereSeparator: { $0.isWhitespace }).prefix(4)
        for argument in leadingArguments.dropFirst() {
            let component = URL(fileURLWithPath: String(argument)).lastPathComponent
            if component == "claude" || component.hasPrefix("claude.") { return "Claude Code" }
            if component == "codex" || component.hasPrefix("codex.") { return "Codex" }
        }
        return nil
    }

    static func friendlyRuntime(_ elapsed: String) -> String {
        let dayParts = elapsed.split(separator: "-", maxSplits: 1).map(String.init)
        let days = dayParts.count == 2 ? Int(dayParts[0]) ?? 0 : 0
        let clock = dayParts.last?.split(separator: ":").compactMap { Int($0) } ?? []
        let hours: Int
        let minutes: Int
        let seconds: Int
        if clock.count == 3 {
            hours = clock[0]; minutes = clock[1]; seconds = clock[2]
        } else if clock.count == 2 {
            hours = 0; minutes = clock[0]; seconds = clock[1]
        } else {
            hours = 0; minutes = 0; seconds = clock.first ?? 0
        }
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        if minutes > 0 { return "\(minutes)m" }
        return "\(seconds)s"
    }

    private func acquireAssertion() -> Bool {
        if isActive { return true }
        let reason = "Keeping developer agents and terminal jobs running while the Mac is idle" as CFString
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &assertionID
        )
        guard result == kIOReturnSuccess else {
            let alert = NSAlert()
            alert.messageText = "Couldn’t start protection"
            alert.informativeText = "macOS rejected the power request (error \(result))."
            alert.alertStyle = .warning
            alert.runModal()
            return false
        }
        isActive = true
        return true
    }

    private func updateRemaining() {
        guard let endDate else { return }
        let seconds = max(0, Int(endDate.timeIntervalSinceNow))
        if seconds == 0 {
            endSession(expired: true)
            return
        }
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        remainingLabel = hours > 0 ? "\(hours)h \(minutes)m remaining" : "\(max(1, minutes))m remaining"
        onStatusRefresh?()
    }

    private func durationName(_ minutes: Int) -> String {
        minutes < 60 ? "\(minutes) minutes" : "\(minutes / 60) hour\(minutes == 60 ? "" : "s")"
    }

    private func publishChange() {
        onStateChange?()
    }
}

struct AgentAwakeView: View {
    @ObservedObject var controller: AwakeController
    @State private var selectedMinutes = 510.0
    @State private var selectedScreenMode = AwakeMode.agentLock

    var body: some View {
        ZStack {
            Color(red: 0.035, green: 0.045, blue: 0.075)
                .ignoresSafeArea()
            ambientBackground

            VStack(spacing: 0) {
                header
                Spacer()
                hero
                Spacer().frame(height: 30)
                if !controller.isActive {
                    sessionSentence
                } else {
                    activeSessionSummary
                }
                Spacer().frame(height: 22)
                actionRow
                Spacer()
                footer
            }
            .padding(.horizontal, 44)
            .padding(.vertical, 28)
        }
        .frame(width: 720, height: 560)
        .preferredColorScheme(.dark)
    }

    private var ambientBackground: some View {
        GeometryReader { proxy in
            ZStack {
                Circle()
                    .fill(Color(red: 0.15, green: 0.48, blue: 1).opacity(0.20))
                    .frame(width: 390, height: 390)
                    .blur(radius: 85)
                    .offset(x: -proxy.size.width * 0.38, y: -proxy.size.height * 0.34)
                Circle()
                    .fill(Color(red: 0.46, green: 0.25, blue: 1).opacity(0.17))
                    .frame(width: 340, height: 340)
                    .blur(radius: 95)
                    .offset(x: proxy.size.width * 0.42, y: proxy.size.height * 0.36)
            }
        }
        .allowsHitTesting(false)
    }

    private var header: some View {
        HStack {
            HStack(spacing: 11) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 42, height: 42)
                    .padding(-2) // The icon file has a clear margin.

                VStack(alignment: .leading, spacing: 1) {
                    Text("Agent Lock")
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                    Text("Your work keeps moving")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            HStack(spacing: 7) {
                Circle()
                    .fill(controller.isActive ? Color.green : Color.white.opacity(0.3))
                    .frame(width: 7, height: 7)
                    .shadow(color: controller.isActive ? .green.opacity(0.8) : .clear, radius: 5)
                Text(controller.isActive ? "KEEPING AWAKE" : "NORMAL SLEEP")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .tracking(1.1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.white.opacity(0.055), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.08), lineWidth: 1))
        }
    }

    private var hero: some View {
        VStack(spacing: 9) {
            Image(systemName: controller.isActive ? "checkmark.circle.fill" : "moon.stars.fill")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(controller.isActive ? Color.green : Color(red: 0.48, green: 0.68, blue: 1))
                .symbolRenderingMode(.hierarchical)
            Text(controller.isActive ? "This Mac is staying awake" : "Keep this Mac awake")
                .font(.system(size: 30, weight: .semibold, design: .rounded))
            Text(controller.isActive ? controller.remainingLabel : agentDetectionLabel)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .animation(.easeInOut(duration: 0.22), value: controller.isActive)
    }

    private var sessionSentence: some View {
        HStack(spacing: 9) {
            Text("For")
                .foregroundStyle(.secondary)
            durationMenu
            Text("using")
                .foregroundStyle(.secondary)
            modeMenu
        }
        .font(.system(size: 15, weight: .medium, design: .rounded))
        .padding(10)
        .background(.white.opacity(0.045), in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.08), lineWidth: 1))
        .accessibilityElement(children: .contain)
    }

    private var durationMenu: some View {
        Menu {
            ForEach(durationPresets.indices, id: \.self) { index in
                let preset = durationPresets[index]
                Button {
                    selectedMinutes = preset.minutes
                } label: {
                    if selectedMinutes == preset.minutes {
                        Label(preset.menuLabel, systemImage: "checkmark")
                    } else {
                        Text(preset.menuLabel)
                    }
                }
            }
        } label: {
            menuLabel(durationDisplayLabel, icon: "clock")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Awake duration")
        .accessibilityValue(durationDisplayLabel)
    }

    private var modeMenu: some View {
        Menu {
            ForEach(AwakeMode.allCases, id: \.self) { mode in
                Button {
                    selectedScreenMode = mode
                } label: {
                    if selectedScreenMode == mode {
                        Label(mode.title, systemImage: "checkmark")
                    } else {
                        Label(mode.title, systemImage: mode.icon)
                    }
                }
            }
        } label: {
            menuLabel(selectedScreenMode.title, icon: selectedScreenMode.icon)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Screen mode")
        .accessibilityValue(selectedScreenMode.title)
    }

    private func menuLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
            Text(title)
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .bold))
                .opacity(0.65)
        }
        .font(.system(size: 13, weight: .semibold, design: .rounded))
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.white.opacity(0.085), in: Capsule())
    }

    private var activeSessionSummary: some View {
        Label(controller.activeMode.title, systemImage: controller.activeMode.icon)
            .font(.system(size: 13, weight: .semibold, design: .rounded))
            .foregroundStyle(Color(red: 0.62, green: 0.78, blue: 1))
    }

    private var actionRow: some View {
        Button {
            controller.isActive ? controller.stop() : beginSession()
        } label: {
            Label(primaryButtonTitle, systemImage: controller.isActive ? "stop.fill" : "play.fill")
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .frame(width: 248, height: 46)
                .background(controller.isActive ? Color.white.opacity(0.10) : Color.blue, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(primaryButtonTitle)
    }

    private var selectedDurationLabel: String {
        if selectedMinutes == 0 { return "0 min" }
        if selectedMinutes >= 510 { return "Until stopped ∞" }
        let minutes = Int(selectedMinutes)
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        let remainder = minutes % 60
        return remainder == 0 ? "\(hours) hr" : "\(hours) hr \(remainder) min"
    }

    private var footer: some View {
        HStack(spacing: 7) {
            Image(systemName: "laptopcomputer")
            Text("Closed-lid use requires Apple’s external display and power setup.")
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(.secondary)
    }

    private var primaryButtonTitle: String {
        if controller.isActive { return "End Awake Session" }
        return "Start Awake Session"
    }

    private func beginSession() {
        let duration = selectedMinutes >= 510 ? nil : Int(selectedMinutes)
        switch selectedScreenMode {
        case .visible: controller.start(minutes: duration, mode: .visible)
        case .agentLock: controller.agentLock(minutes: duration)
        case .appleLock: controller.appleLock(minutes: duration)
        }
    }

    private var agentDetectionLabel: String {
        let count = controller.agentSessions.count
        if count == 0 { return "Watching for Claude Code and Codex" }
        return "\(count) agent\(count == 1 ? "" : "s") detected"
    }

    private var durationDisplayLabel: String {
        durationPresets.first(where: { $0.minutes == selectedMinutes })?.displayLabel ?? selectedDurationLabel
    }

    private var durationPresets: [(minutes: Double, displayLabel: String, menuLabel: String)] {
        [
            (30, "30 min", "30 minutes"),
            (60, "1 hour", "1 hour"),
            (120, "2 hours", "2 hours"),
            (240, "4 hours", "4 hours"),
            (480, "8 hours", "8 hours"),
            (510, "Until stopped", "Until stopped")
        ]
    }
}

final class PrivacyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

struct AgentLockView: View {
    @ObservedObject var controller: AwakeController
    let unlock: () -> Void
    let useAppleLock: () -> Void

    var body: some View {
        ZStack {
            Color(red: 0.025, green: 0.032, blue: 0.060).ignoresSafeArea()
            Circle()
                .fill(Color.blue.opacity(0.16))
                .frame(width: 560, height: 560)
                .blur(radius: 120)
                .offset(x: -330, y: -250)
            Circle()
                .fill(Color.purple.opacity(0.14))
                .frame(width: 520, height: 520)
                .blur(radius: 130)
                .offset(x: 380, y: 290)

            VStack(spacing: 20) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 104, height: 104)
                    .padding(-6) // The icon file has a clear margin.
                .shadow(color: .purple.opacity(0.35), radius: 28, y: 12)

                VStack(spacing: 7) {
                    Text("Agent Lock")
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                    Text(controller.isActive ? "Your screen is private. Your work stays awake." : "Your screen is still private. The awake session has ended.")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    Circle().fill(controller.isActive ? Color.green : Color.white.opacity(0.3)).frame(width: 8, height: 8)
                    Text(controller.isActive ? "MAC IS STAYING AWAKE" : "NORMAL SLEEP")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .tracking(1.2)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(.white.opacity(0.06), in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.08), lineWidth: 1))

                agentStatusPanel

                VStack(spacing: 10) {
                    Button(action: unlock) {
                        Label("Unlock with Touch ID or Password", systemImage: "touchid")
                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                            .frame(width: 300)
                            .padding(.vertical, 13)
                            .background(Color.blue, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Unlock Agent Lock with Touch ID or password")

                    Button("Use Apple Lock Instead", action: useAppleLock)
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color(red: 0.50, green: 0.72, blue: 1))
                        .accessibilityLabel("Switch to secure Apple Lock")
                }

                Text("Keeping awake prevents sleep; Agent Lock adds privacy. Apple Lock provides system security.")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(.dark)
    }

    private var agentStatusPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(controller.agentSessions.isEmpty ? "AGENT STATUS" : "\(controller.agentSessions.count) AGENT\(controller.agentSessions.count == 1 ? "" : "S") DETECTED")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .tracking(1.15)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(controller.isActive ? controller.remainingLabel : "Session ended")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color(red: 0.55, green: 0.74, blue: 1))
            }

            if controller.agentSessions.isEmpty {
                HStack(spacing: 12) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.45))
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Watching for Claude Code and Codex")
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                        Text(controller.isActive ? "Your Mac remains awake even when no agent is detected." : "Your Mac can sleep normally.")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            } else {
                ForEach(Array(controller.agentSessions.prefix(3))) { agent in
                    HStack(spacing: 13) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(agent.tint.opacity(0.16))
                            Image(systemName: agent.symbol)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(agent.tint)
                        }
                        .frame(width: 38, height: 38)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(agent.name)
                                .font(.system(size: 13, weight: .semibold, design: .rounded))
                            Text(agent.processCount > 1 ? "\(agent.project) • \(agent.processCount) processes" : agent.project)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 3) {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(agent.isBusy ? Color.green : Color.white.opacity(0.38))
                                    .frame(width: 6, height: 6)
                                Text(agent.status)
                                    .font(.system(size: 10, weight: .bold, design: .rounded))
                                    .tracking(0.8)
                            }
                            Text(agent.runtime)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                }
            }

            Text("Local process signal only • Busy is a CPU hint • prompts are never read")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 560)
        .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(.white.opacity(0.08), lineWidth: 1))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    private let controller = AwakeController()
    private var statusItem: NSStatusItem!
    private var window: NSWindow!
    private var privacyWindows: [NSWindow] = []
    private var retiredPrivacyWindows: [NSWindow] = []
    private var unlockContext: LAContext?
    private var isUnlocking = false
    private var isLocked = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let iconURL = Bundle.main.url(forResource: "AgentAwake", withExtension: "icns"),
           let appIcon = NSImage(contentsOf: iconURL) {
            NSApplication.shared.applicationIconImage = appIcon
        }
        createWindow()
        rebuildMainMenu()
        createStatusItem()
        controller.onStateChange = { [weak self] in
            self?.rebuildMenu()
            self?.rebuildMainMenu()
        }
        controller.onStatusRefresh = { [weak self] in self?.rebuildMenu() }
        controller.onAgentLockRequested = { [weak self] in self?.showAgentLock() }
        controller.onSessionExpired = { [weak self] in
            // Leave the privacy screen up: turning the display off only locks the
            // Mac when macOS is set to ask for a password immediately.
            guard let self, self.isLocked else { return }
            self.controller.lockScreenNow()
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        // Once macOS itself is locked, its password can take over from this screen.
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(macDidLock),
            name: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        controller.startAgentMonitoring()
        showWindow()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Quitting would drop the privacy screen, so unlock first. macOS gives a
        // reason when it is logging out or shutting down, and those still work.
        let systemReason = NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))
        return isLocked && systemReason == nil ? .terminateCancel : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.onStateChange = nil
        controller.onStatusRefresh = nil
        controller.onAgentLockRequested = nil
        controller.onSessionExpired = nil
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        controller.tearDown()
    }

    private func createWindow() {
        let root = AgentAwakeView(controller: controller)
        window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.setContentSize(NSSize(width: 720, height: 560))
        window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.backgroundColor = NSColor(
            calibratedRed: 0.035,
            green: 0.045,
            blue: 0.075,
            alpha: 1
        )
        window.isOpaque = true
        window.hasShadow = true
        window.center()
        window.delegate = self
    }

    private func createStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: 30)
        statusItem.button?.imageScaling = .scaleProportionallyDown
        rebuildMenu()
    }

    private func rebuildMainMenu() {
        let mainMenu = NSMenu(title: "Main Menu")
        let appMenuItem = NSMenuItem(title: "Agent Lock", action: nil, keyEquivalent: "")
        let appMenu = NSMenu(title: "Agent Lock")

        appMenu.addItem(menuItem("About Agent Lock", #selector(showAbout), ""))
        appMenu.addItem(.separator())
        appMenu.addItem(menuItem("Show Agent Lock", #selector(showWindow), "o"))
        appMenu.addItem(menuItem(controller.isActive ? "Stop Keeping Awake" : "Keep Mac Awake", #selector(toggleProtection), "k"))
        appMenu.addItem(.separator())
        appMenu.addItem(menuItem(controller.isActive ? "Show Agent Lock" : "Start Agent Lock", #selector(agentLock), "l"))
        appMenu.addItem(menuItem(controller.isActive ? "Switch to Apple Lock" : "Start with Apple Lock", #selector(appleLock), ""))
        appMenu.addItem(.separator())
        appMenu.addItem(menuItem("Lock Screen Settings…", #selector(openLockSettings), ","))
        appMenu.addItem(launchAtLoginMenuItem())
        appMenu.addItem(.separator())
        appMenu.addItem(menuItem("Quit Agent Lock", #selector(quitApp), "q"))

        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)
        NSApp.mainMenu = mainMenu
    }

    private func rebuildMenu() {
        let menu = NSMenu()
        let state = NSMenuItem(title: controller.isActive ? "Mac is staying awake" : "Mac can sleep normally", action: nil, keyEquivalent: "")
        state.isEnabled = false
        menu.addItem(state)
        if controller.isActive {
            let remaining = NSMenuItem(title: controller.remainingLabel, action: nil, keyEquivalent: "")
            remaining.isEnabled = false
            menu.addItem(remaining)
        }
        let agentCount = controller.agentSessions.count
        let agents = NSMenuItem(
            title: agentCount == 0 ? "No agents detected" : "\(agentCount) agent\(agentCount == 1 ? "" : "s") detected",
            action: nil,
            keyEquivalent: ""
        )
        agents.isEnabled = false
        menu.addItem(agents)
        menu.addItem(.separator())
        menu.addItem(menuItem("Open Agent Lock…", #selector(showWindow), "o"))
        menu.addItem(menuItem(controller.isActive ? "Stop Keeping Awake" : "Keep Mac Awake", #selector(toggleProtection), "k"))
        menu.addItem(menuItem(controller.isActive ? "Show Agent Lock" : "Start Agent Lock", #selector(agentLock), "l"))
        menu.addItem(menuItem(controller.isActive ? "Switch to Apple Lock" : "Start with Apple Lock", #selector(appleLock), ""))
        menu.addItem(.separator())
        menu.addItem(launchAtLoginMenuItem())
        menu.addItem(.separator())
        menu.addItem(menuItem("Quit Agent Lock", #selector(quitApp), "q"))
        statusItem.menu = menu
        let symbolName = controller.isActive ? "bolt.shield.fill" : "bolt.shield"
        let symbol = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: controller.isActive ? "Agent Lock protection on" : "Agent Lock protection off"
        )
        let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        let configuredSymbol = symbol?.withSymbolConfiguration(configuration)
        configuredSymbol?.isTemplate = true
        statusItem.button?.image = configuredSymbol
        statusItem.button?.toolTip = controller.isActive ? "Agent Lock — Mac is staying awake" : "Agent Lock — Normal sleep"
    }

    private func menuItem(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func launchAtLoginMenuItem() -> NSMenuItem {
        let needsApproval = SMAppService.mainApp.status == .requiresApproval
        let item = menuItem(needsApproval ? "Launch at Login — Approval Required" : "Launch at Login", #selector(toggleLaunchAtLogin), "")
        item.state = SMAppService.mainApp.status == .enabled ? .on : (needsApproval ? .mixed : .off)
        return item
    }

    @objc private func showWindow() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func showAbout() {
        NSApp.orderFrontStandardAboutPanel(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func openLockSettings() {
        controller.openLockSettings()
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else if SMAppService.mainApp.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            } else {
                try SMAppService.mainApp.register()
            }
            rebuildMenu()
            rebuildMainMenu()
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn’t update Launch at Login"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            alert.runModal()
        }
    }

    @objc private func toggleProtection() {
        controller.isActive ? controller.stop() : controller.start()
    }

    @objc private func agentLock() {
        controller.showAgentLockPreservingSession()
    }

    @objc private func appleLock() {
        controller.useAppleLockPreservingSession()
    }

    private func showAgentLock() {
        isLocked = true
        hidePrivacyWindows()
        privacyWindows = NSScreen.screens.map { screen in
            let root = AgentLockView(
                controller: controller,
                unlock: { [weak self] in self?.authenticateAndUnlock() },
                useAppleLock: { [weak self] in self?.controller.useAppleLockPreservingSession() }
            )
            let lockWindow = PrivacyWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false,
                screen: screen
            )
            lockWindow.contentViewController = NSHostingController(rootView: root)
            lockWindow.setFrame(screen.frame, display: true)
            lockWindow.level = .screenSaver
            lockWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            lockWindow.backgroundColor = NSColor(calibratedRed: 0.025, green: 0.032, blue: 0.060, alpha: 1)
            lockWindow.isOpaque = true
            lockWindow.orderFrontRegardless()
            return lockWindow
        }
        privacyWindows.first?.makeKey()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func authenticateAndUnlock() {
        guard !isUnlocking else { return }
        let context = LAContext()
        var error: NSError?
        if !context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error),
           error?.code == LAError.passcodeNotSet.rawValue {
            // This Mac has no password to check, so never trap its owner here.
            closeAgentLock()
            return
        }
        isUnlocking = true
        unlockContext = context
        context.localizedCancelTitle = "Stay Locked"
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock Agent Lock") { [weak self, context] success, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isUnlocking = false
                self.unlockContext = nil
                if success { self.closeAgentLock() }
                withExtendedLifetime(context) {}
            }
        }
    }

    /// Only call this once the person has authenticated, here or with macOS.
    private func closeAgentLock() {
        isLocked = false
        hidePrivacyWindows()
    }

    @objc private func macDidLock() {
        guard Self.macAsksForPasswordImmediately() else { return }
        closeAgentLock()
    }

    /// With a password delay, waking the display could show the desktop, so the
    /// privacy screen only hands over to macOS when there is no delay.
    private static func macAsksForPasswordImmediately() -> Bool {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/sysadminctl")
        process.arguments = ["-screenLock", "status"]
        process.standardOutput = output
        process.standardError = output
        guard (try? process.run()) != nil else { return false }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).contains("delay is immediate")
    }

    /// Covers the app, menu bar and Dock menus, including their shortcuts.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        !isLocked
    }

    private func hidePrivacyWindows() {
        let windows = privacyWindows
        privacyWindows.removeAll()
        windows.forEach { $0.orderOut(nil) }
        // AppKit/SwiftUI teardown of a screen-saver-level hosting window can
        // over-release Objective-C objects during event-loop autorelease pool
        // cleanup. Keep the hidden hosts alive until app termination.
        retiredPrivacyWindows.append(contentsOf: windows)
    }

    @objc private func screenParametersChanged() {
        guard isLocked else { return }
        showAgentLock()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showWindow() }
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(menuItem("Open Agent Lock", #selector(showWindow), ""))
        menu.addItem(menuItem(controller.isActive ? "Stop Keeping Awake" : "Keep Mac Awake", #selector(toggleProtection), ""))
        menu.addItem(menuItem(controller.isActive ? "Show Agent Lock" : "Start Agent Lock", #selector(agentLock), ""))
        return menu
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}

private func runSelfTests() -> Int32 {
    var failures: [String] = []
    let expected = [(0, 0), (4, 120), (8, 240), (12, 360), (16, 480), (17, 510)]
    for (step, minutes) in expected where DurationScale.minutes(forStep: step) != minutes {
        failures.append("duration step \(step)")
    }
    for step in 0...DurationScale.finalStep {
        let minutes = DurationScale.minutes(forStep: step)
        if DurationScale.step(forMinutes: Double(minutes)) != step {
            failures.append("duration round trip \(step)")
        }
    }
    if AwakeController.friendlyRuntime("07-09:03:22") != "7d 9h" { failures.append("day runtime") }
    if AwakeController.friendlyRuntime("01:05:03") != "1h 5m" { failures.append("hour runtime") }
    if AwakeController.friendlyRuntime("00:42") != "42s" { failures.append("second runtime") }
    if AwakeController.agentName(for: "/opt/homebrew/bin/codex --model test") != "Codex" { failures.append("Codex detection") }
    if AwakeController.agentName(for: "/opt/homebrew/bin/claude --resume") != "Claude Code" { failures.append("Claude detection") }
    if AwakeController.agentName(for: "/bin/zsh -l") != nil { failures.append("false agent detection") }
    if AwakeController.agentName(for: "/Users/me/Library/Application Support/Claude/claude-code/2.0/claude.app/Contents/MacOS/claude --resume") != "Claude Code" { failures.append("Claude Code path with a space") }
    if AwakeController.agentName(for: "/Applications/Claude.app/Contents/MacOS/Claude") != nil { failures.append("Claude desktop app counted") }
    if AwakeController.agentName(for: "/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper --type=gpu") != nil { failures.append("Claude desktop helper counted") }
    if failures.isEmpty {
        print("SELF_TEST_PASS")
        return 0
    }
    print("SELF_TEST_FAIL: \(failures.joined(separator: ", "))")
    return 1
}

if CommandLine.arguments.contains("--self-test") {
    exit(runSelfTests())
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
