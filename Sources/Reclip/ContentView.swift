import SwiftUI
import ScreenCaptureKit
import AVFoundation
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var recorder = ScreenRecorder()
    @StateObject private var prefs = RecordingPreferences()
    @StateObject private var micLevel = MicLevelMonitor()
    @StateObject private var thumbnails = SourceThumbnails()
    @StateObject private var recents = RecentProjects()
    @StateObject private var theme = ThemePreference()
    /// Observed so switching language redraws immediately. Views hold the resolved
    /// string rather than a key, so the tree has to be rebuilt — see `.id` on the body.
    @ObservedObject private var loc = Localization.shared
    @Environment(\.accessibilityReduceMotion) private var reduce

    enum SourceKind: String, CaseIterable, Identifiable {
        case display = "Display"
        case window = "Window"
        var id: String { rawValue }
        var symbol: String { self == .display ? "display" : "macwindow" }
    }

    @State private var sourceKind: SourceKind = .display
    @State private var displays: [SCDisplay] = []
    @State private var windows: [SCWindow] = []
    @State private var selectedDisplayID: CGDirectDisplayID?
    @State private var selectedWindowID: CGWindowID?
    @State private var feedback = Feedback(.status, L("Pick what to capture, then press ⌘R."))
    @State private var lastSavedURL: URL?
    @State private var appeared = false
    @State private var countdownRemaining: Int?
    @State private var countdownTask: Task<Void, Never>?
    @State private var showPermissions = false
    @State private var showWebcamPreview = false

    struct Feedback: Equatable {
        let kind: FeedbackKind
        let message: String
        init(_ kind: FeedbackKind, _ message: String) { self.kind = kind; self.message = message }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Space.l) {
                header
                    .stagger(0, appeared: appeared, reduce: reduce)

                sourceCard
                    .stagger(1, appeared: appeared, reduce: reduce)

                captureCard
                    .stagger(2, appeared: appeared, reduce: reduce)

                destinationCard
                    .stagger(3, appeared: appeared, reduce: reduce)

                recordControls
                    .stagger(4, appeared: appeared, reduce: reduce)

                FeedbackLine(kind: feedback.kind, message: feedback.message)
                    .padding(.horizontal, Space.xs)
                    .animation(Motion.enter(reduce), value: feedback)

                if let url = lastSavedURL, !recorder.isRecording {
                    resultCard(url)
                        .transition(.rise(reduce))
                }

                if !recents.urls.isEmpty {
                    RecentProjectsCard(recents: recents, disabled: recorder.isRecording)
                        .transition(.rise(reduce))
                }

                openButtons
                    .padding(.top, Space.xs)
            }
            .padding(Space.xl)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        // Rebuild the whole tree when the language changes. Each view resolves its strings
        // inside its own body, so SwiftUI would otherwise diff the child structs as equal
        // and skip them, leaving the screen in the language it was drawn in.
        .id(loc.language)
        .background(
            LinearGradient(colors: [Palette.canvasTop, Palette.canvasBottom],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
        )
        .overlay {
            if let remaining = countdownRemaining {
                CountdownOverlay(remaining: remaining) { cancelCountdown() }
            }
        }
        .animation(Motion.enter(reduce), value: countdownRemaining)
        .task {
            await refreshSources()
            withAnimation(Motion.enter(reduce)) { appeared = true }
        }
        .onChange(of: sourceKind) { Task { await refreshSources() } }
        // The meter is a pre-flight check: it runs while the mic is enabled and idle, and
        // hands the device back the moment a take starts.
        .onChange(of: recorder.captureMicrophone) { _, on in
            if on && !recorder.isRecording { micLevel.start() } else { micLevel.stop() }
        }
        .onChange(of: recorder.isRecording) { _, on in
            if on { micLevel.stop() } else if recorder.captureMicrophone { micLevel.start() }
            // Both the meter and the preview borrow devices the recorder is about to want.
            // They hand them back on record and take them again when the take ends.
            if on { WebcamPreviewPanel.shared.hide() } else { syncWebcamPreview(showWebcamPreview) }
        }
        .onChange(of: showWebcamPreview) { _, on in syncWebcamPreview(on) }
        .onChange(of: recorder.captureWebcam) { _, on in
            if !on { showWebcamPreview = false } else { syncWebcamPreview(showWebcamPreview) }
        }
        .onChange(of: recorder.webcamDeviceID) { _, _ in
            // Re-open on the newly chosen camera.
            if showWebcamPreview { WebcamPreviewPanel.shared.hide(); syncWebcamPreview(true) }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in recents.reload() }
        .onDisappear {
            micLevel.stop()
            countdownTask?.cancel()
            WebcamPreviewPanel.shared.hide()
        }
        .sheet(isPresented: $showPermissions) { permissionSheet }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: Space.m) {
            ZStack {
                RoundedRectangle(cornerRadius: Radius.badge, style: .continuous)
                    .fill(
                        LinearGradient(colors: [Palette.accent, Palette.accent.opacity(0.72)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 38, height: 38)
                    .shadow(color: Palette.accent.opacity(0.35), radius: 10, y: 4)
                Image(systemName: "record.circle")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text("Reclip").displayType()
                Text(L("Record, polish, export"))
                    .captionType()
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: Space.s)

            statusPill
        }
    }

    /// Answers "what is the app doing right now?" without reading the log line.
    private var statusPill: some View {
        HStack(spacing: 6) {
            if recorder.isRecording {
                if recorder.isPaused {
                    Circle().fill(Palette.warning).frame(width: 7, height: 7)
                    Text(L("Paused"))
                } else {
                    RecordPulse(size: 7)
                    Text(L("Recording"))
                }
            } else {
                Circle()
                    .fill(hasSelection ? Palette.success : Palette.warning)
                    .frame(width: 7, height: 7)
                Text(hasSelection ? L("Ready") : L("No source"))
            }
        }
        .captionType()
        .foregroundStyle(.secondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.05), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 1))
        .animation(Motion.move(reduce), value: recorder.isRecording)
        .animation(Motion.move(reduce), value: recorder.isPaused)
    }

    // MARK: - Source

    private var sourceCard: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            SectionHeader(title: "Source")

            Picker("", selection: $sourceKind) {
                ForEach(SourceKind.allCases) { kind in
                    Label(kind.rawValue, systemImage: kind.symbol).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(recorder.isRecording)

            sourcePicker

            if needsPermission {
                permissionHint
                    .transition(.rise(reduce, distance: 6))
            }
        }
        .card()
        .animation(Motion.move(reduce), value: needsPermission)
    }

    private var needsPermission: Bool {
        sourceKind == .display && displays.isEmpty
    }

    private var permissionHint: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            FeedbackLine(kind: .warning,
                         message: "Reclip needs Screen Recording permission before it can see your displays.")
            Button(L("Open Privacy Settings")) {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(ActionButtonStyle(variant: .secondary, fullWidth: false))
        }
        .padding(Space.m)
        .background(Palette.warning.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
    }

    /// A grid of live thumbnails. Two columns fit the recorder's width while leaving each
    /// tile wide enough that a window is recognisable from its contents.
    private var tileColumns: [GridItem] {
        [GridItem(.flexible(), spacing: Space.s), GridItem(.flexible(), spacing: Space.s)]
    }

    @ViewBuilder
    private var sourcePicker: some View {
        switch sourceKind {
        case .display where displays.isEmpty, .window where windows.isEmpty:
            // An empty picker is a dead control; say what's missing instead.
            HStack(spacing: 6) {
                Image(systemName: "rectangle.dashed")
                Text(sourceKind == .display ? L("No displays available yet")
                                            : L("No windows open to record"))
            }
            .captionType()
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 5)
        case .display:
            LazyVGrid(columns: tileColumns, spacing: Space.s) {
                ForEach(displays, id: \.displayID) { d in
                    SourceTile(title: "Display \(d.displayID)",
                               subtitle: "\(d.width)×\(d.height)",
                               preview: thumbnails.preview(forKey: SourceThumbnails.key(display: d)),
                               isSelected: selectedDisplayID == d.displayID) {
                        selectedDisplayID = d.displayID
                    }
                }
            }
            .disabled(recorder.isRecording)
        case .window:
            // Long window lists shouldn't push the record button off the card.
            ScrollView {
                LazyVGrid(columns: tileColumns, spacing: Space.s) {
                    ForEach(windows, id: \.windowID) { w in
                        SourceTile(title: w.owningApplication?.applicationName ?? "App",
                                   subtitle: (w.title?.isEmpty == false ? w.title! : "Untitled"),
                                   preview: thumbnails.preview(forKey: SourceThumbnails.key(window: w)),
                                   isSelected: selectedWindowID == w.windowID) {
                            selectedWindowID = w.windowID
                        }
                    }
                }
                .padding(.bottom, 2)
            }
            .frame(maxHeight: 260)
            .disabled(recorder.isRecording)
        }
    }

    // MARK: - Capture options

    private var captureCard: some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader(title: "Capture")

            ToggleRow(icon: "speaker.wave.2.fill",
                      title: "System audio",
                      subtitle: "Everything you hear on this Mac",
                      isOn: $recorder.captureSystemAudio,
                      enabled: !recorder.isRecording)

            ToggleRow(icon: "mic.fill",
                      title: "Microphone",
                      subtitle: "Your voice, on its own track",
                      isOn: $recorder.captureMicrophone,
                      enabled: !recorder.isRecording)

            if recorder.captureMicrophone {
                VStack(alignment: .leading, spacing: Space.s) {
                    devicePicker(title: "Input",
                                 devices: recorder.availableMicrophones,
                                 selection: $recorder.microphoneDeviceID)
                    // The meter proves the chosen input is live before a take, not after.
                    LevelMeter(level: micLevel.level)
                }
                .padding(.leading, 38)
                .transition(.rise(reduce, distance: 6))
            }

            ToggleRow(icon: "person.crop.circle.fill",
                      title: "Webcam",
                      subtitle: WebcamRecorder.hasCamera
                          ? "Recorded alongside, placed later in the editor"
                          : "No camera detected",
                      isOn: $recorder.captureWebcam,
                      enabled: !recorder.isRecording && WebcamRecorder.hasCamera)

            if recorder.captureWebcam {
                VStack(alignment: .leading, spacing: Space.s) {
                    devicePicker(title: "Camera",
                                 devices: recorder.availableCameras,
                                 selection: $recorder.webcamDeviceID)
                    ToggleRow(title: "Floating preview",
                              subtitle: "A small always-on-top view of your camera. Never appears in the recording.",
                              isOn: $showWebcamPreview, emphasis: .control)
                }
                .padding(.leading, 38)
                .transition(.rise(reduce, distance: 6))
            }

            ToggleRow(icon: "cursorarrow",
                      title: "Show cursor",
                      subtitle: "Bakes the live pointer into the capture. Turn it off to draw a clean one in the editor.",
                      isOn: $recorder.showCursor,
                      enabled: !recorder.isRecording)
        }
        .card(padding: Space.m)
        .animation(Motion.move(reduce), value: recorder.captureMicrophone)
        .animation(Motion.move(reduce), value: recorder.captureWebcam)
    }

    private func devicePicker(title: String, devices: [CaptureDeviceInfo],
                              selection: Binding<String?>) -> some View {
        HStack {
            Text(title).captionType().foregroundStyle(.secondary)
            Spacer(minLength: Space.s)
            Picker("", selection: selection) {
                Text(L("System default")).tag(String?.none)
                ForEach(devices) { d in Text(d.name).tag(Optional(d.id)) }
            }
            .labelsHidden()
            .frame(maxWidth: 220)
            .disabled(recorder.isRecording)
        }
    }

    // MARK: - Destination and timing

    private var destinationCard: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            SectionHeader(title: "Before you start")

            HStack {
                Text(L("Countdown")).controlLabelType()
                Spacer(minLength: Space.s)
                Picker("", selection: $prefs.countdownSeconds) {
                    Text(L("None")).tag(0)
                    Text("3s").tag(3)
                    Text("5s").tag(5)
                    Text("10s").tag(10)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 220)
                .disabled(recorder.isRecording)
            }

            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L("Save to")).controlLabelType()
                    Text(prefs.folder.path)
                        .captionType()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                Spacer(minLength: Space.s)
                Button(L("Change…")) { prefs.chooseFolder() }
                    .buttonStyle(ActionButtonStyle(variant: .secondary, fullWidth: false))
                    .disabled(recorder.isRecording)
            }

            HStack {
                Text(L("Appearance")).controlLabelType()
                Spacer(minLength: Space.s)
                Picker("", selection: $theme.theme) {
                    ForEach(AppTheme.allCases) { Text(L($0.label)).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 220)
            }

            // Each language names itself, so a reader finds theirs without reading English.
            HStack {
                Text(L("Language")).controlLabelType()
                Spacer(minLength: Space.s)
                Picker("", selection: $loc.language) {
                    ForEach(AppLanguage.allCases) {
                        Text($0 == .system ? L("System default") : $0.label).tag($0)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 220)
            }

            Button {
                showPermissions = true
            } label: {
                Label(L("Check permissions"), systemImage: "lock.shield")
            }
            .buttonStyle(ActionButtonStyle(variant: .quiet, fullWidth: false))
        }
        .card(padding: Space.m)
    }

    private var permissionSheet: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L("Permissions")).displayType()
                    Text(L("What Reclip needs, and why"))
                        .captionType()
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: Space.s)
                Button { showPermissions = false } label: {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .bold))
                }
                .buttonStyle(ActionButtonStyle(variant: .quiet, fullWidth: false))
                .keyboardShortcut(.escape, modifiers: [])
                .accessibilityLabel(L("Close"))
            }

            PermissionRow(title: "Screen Recording",
                          detail: "Required — without it there is nothing to capture.",
                          status: displays.isEmpty ? .denied : .authorized,
                          settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
            PermissionRow(title: "Microphone",
                          detail: "Only needed when you record your voice.",
                          status: CapturePermission.fromAVStatus(
                            AVCaptureDevice.authorizationStatus(for: .audio)),
                          settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
            PermissionRow(title: "Camera",
                          detail: "Only needed for the webcam bubble.",
                          status: CapturePermission.fromAVStatus(
                            AVCaptureDevice.authorizationStatus(for: .video)),
                          settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")

            Text(L("macOS only re-reads these when an app launches, so quit and reopen Reclip after granting one."))
                .captionType()
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(Space.xl)
        .frame(width: 400)
    }

    // MARK: - Record

    @ViewBuilder
    private var recordControls: some View {
        VStack(spacing: Space.m) {
            if recorder.isRecording {
                HStack(spacing: Space.s) {
                    if recorder.isPaused {
                        Circle().fill(Palette.warning).frame(width: 9, height: 9)
                    } else {
                        RecordPulse()
                    }
                    Text(timeString(recorder.elapsed))
                        .font(.system(size: 34, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .tracking(-0.5)
                        .contentTransition(.numericText())
                        .animation(Motion.enter(reduce), value: Int(recorder.elapsed))
                }
                .foregroundStyle(recorder.isPaused ? Palette.warning : Palette.accent)

                Button { Task { await stop() } } label: {
                    Label(L("Stop Recording"), systemImage: "stop.fill")
                }
                .buttonStyle(ActionButtonStyle(variant: .prominent, tint: Palette.accent))
                .keyboardShortcut("r", modifiers: .command)

                HStack(spacing: Space.s) {
                    Button {
                        if recorder.isPaused { recorder.resume() } else { recorder.pause() }
                    } label: {
                        Label(recorder.isPaused ? L("Resume") : L("Pause"),
                              systemImage: recorder.isPaused ? "play.fill" : "pause.fill")
                    }
                    .buttonStyle(ActionButtonStyle(variant: .secondary))

                    Button(role: .destructive) { Task { await cancelTake() } } label: {
                        Label(L("Discard"), systemImage: "trash")
                    }
                    .buttonStyle(ActionButtonStyle(variant: .secondary))
                }
            } else {
                Button { startWithCountdown() } label: {
                    Label(L("Start Recording"), systemImage: "record.circle.fill")
                }
                .buttonStyle(ActionButtonStyle(variant: .prominent, tint: Palette.accent))
                .disabled(!hasSelection || countdownRemaining != nil)
                .keyboardShortcut("r", modifiers: .command)
            }
        }
        .animation(Motion.move(reduce), value: recorder.isRecording)
        .animation(Motion.move(reduce), value: recorder.isPaused)
    }

    // MARK: - Result

    private func resultCard(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Palette.success)
                VStack(alignment: .leading, spacing: 1) {
                    Text(L("Recording saved")).titleType()
                    Text(url.lastPathComponent)
                        .captionType()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: Space.s) {
                Button { EditorWindow.show(for: url) } label: {
                    Label(L("Polish & Export"), systemImage: "wand.and.stars")
                }
                .buttonStyle(ActionButtonStyle(variant: .prominent))

                Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                    Label(L("Reveal"), systemImage: "folder")
                }
                .buttonStyle(ActionButtonStyle(variant: .secondary, fullWidth: false))
            }
        }
        .card()
    }

    private var openButtons: some View {
        HStack(spacing: Space.s) {
            Button { openRecording() } label: {
                Label(L("Open a recording…"), systemImage: "folder.badge.plus")
            }
            .buttonStyle(ActionButtonStyle(variant: .quiet, fullWidth: false))
            .disabled(recorder.isRecording)
            .keyboardShortcut("o", modifiers: .command)

            Button { openProject() } label: {
                Label(L("Open a project…"), systemImage: "doc.badge.gearshape")
            }
            .buttonStyle(ActionButtonStyle(variant: .quiet, fullWidth: false))
            .disabled(recorder.isRecording)
            .help(L("Opens a .reclip project alongside its recording"))
        }
    }

    private var hasSelection: Bool {
        switch sourceKind {
        case .display: return selectedDisplayID != nil
        case .window: return selectedWindowID != nil
        }
    }

    // MARK: - Actions

    private func openRecording() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            EditorWindow.show(for: url)
        }
    }

    /// Opening a `.reclip` opens the recording it describes — the project is the settings,
    /// the movie is the subject, and the editor needs both.
    private func openProject() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "reclip") ?? .json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let project = try? ReclipProject.load(from: url) else {
            feedback = Feedback(.error, L("That project file could not be read."))
            return
        }
        let movie = url.deletingLastPathComponent().appendingPathComponent(project.sourceFileName)
        guard FileManager.default.fileExists(atPath: movie.path) else {
            feedback = Feedback(.error, L("The recording this project points at (%@) isn't next to it.",
                                        project.sourceFileName))
            return
        }
        EditorWindow.show(for: movie)
    }

    private func refreshSources() async {
        do {
            switch sourceKind {
            case .display:
                let list = try await recorder.availableDisplays()
                displays = list
                if selectedDisplayID == nil || !list.contains(where: { $0.displayID == selectedDisplayID }) {
                    selectedDisplayID = list.first?.displayID
                }
                thumbnails.load(displays: list)
                feedback = list.isEmpty
                    ? Feedback(.warning, L("No displays visible yet — grant Screen Recording access to continue."))
                    : Feedback(.status, L("Pick what to capture, then press ⌘R."))
            case .window:
                let list = try await recorder.availableWindows()
                windows = list
                if selectedWindowID == nil || !list.contains(where: { $0.windowID == selectedWindowID }) {
                    selectedWindowID = list.first?.windowID
                }
                thumbnails.load(windows: list)
                feedback = list.isEmpty
                    ? Feedback(.warning, L("No open windows to record right now."))
                    : Feedback(.status, L("Recording a single window keeps the rest of your desktop private."))
            }
        } catch {
            feedback = Feedback(.error, L("Could not list sources: %@", error.localizedDescription))
        }
    }

    /// Runs the countdown (if any), then starts. Escape during the count aborts without
    /// having touched the capture stack.
    private func startWithCountdown() {
        guard prefs.countdownSeconds > 0 else {
            Task { await start() }
            return
        }
        countdownTask?.cancel()
        countdownTask = Task { @MainActor in
            var remaining = prefs.countdownSeconds
            countdownRemaining = remaining
            while remaining > 0 {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { countdownRemaining = nil; return }
                remaining -= 1
                countdownRemaining = remaining > 0 ? remaining : nil
            }
            await start()
        }
    }

    private func cancelCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
        countdownRemaining = nil
        feedback = Feedback(.status, L("Countdown cancelled."))
    }

    private func start() async {
        let source: CaptureSource?
        switch sourceKind {
        case .display: source = selectedDisplayID.map { .display($0) }
        case .window: source = selectedWindowID.map { .window($0) }
        }
        guard let source else { return }
        withAnimation(Motion.enter(reduce)) { lastSavedURL = nil }
        do {
            try await recorder.start(source: source, to: prefs.outputURL())
            feedback = Feedback(.status, L("Recording. Press ⌘R again to stop."))
        } catch {
            feedback = Feedback(.error, L("Failed to start: %@", error.localizedDescription))
        }
    }

    private func stop() async {
        do {
            try await recorder.stop()
            let url = recorder.outputURL
            withAnimation(Motion.settle(reduce)) { lastSavedURL = url }
            feedback = Feedback(.success, L("Saved to %@.", prefs.folderLabel))
        } catch {
            feedback = Feedback(.error, L("Failed to stop: %@", error.localizedDescription))
        }
    }

    private func cancelTake() async {
        await recorder.discard()
        withAnimation(Motion.enter(reduce)) { lastSavedURL = nil }
        feedback = Feedback(.status, L("Take discarded — nothing was saved."))
    }

    /// The preview owns the camera only while idle; `WebcamRecorder` takes it for the take.
    private func syncWebcamPreview(_ wanted: Bool) {
        if wanted && recorder.captureWebcam {
            WebcamPreviewPanel.shared.show(deviceID: recorder.webcamDeviceID)
        } else {
            WebcamPreviewPanel.shared.hide()
        }
    }

    private func windowLabel(_ w: SCWindow) -> String {
        let app = w.owningApplication?.applicationName ?? "App"
        let title = w.title ?? ""
        return title.isEmpty ? app : "\(app)  ·  \(title)"
    }

    private func timeString(_ t: TimeInterval) -> String {
        let s = Int(t)
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
