import AppKit
import AVFoundation
import SwiftUI

/// A small always-on-top camera preview, so you can see yourself while recording.
///
/// Recordly floats one of these over its HUD. The point isn't vanity: framing drifts, and
/// finding out after a take that you were half out of shot is the expensive way to learn it.
///
/// It runs its own short-lived `AVCaptureSession` for preview only — the take itself is
/// recorded by `WebcamRecorder`. Two sessions on one camera is fine on macOS, but the
/// preview yields as soon as recording starts so it can never contend for the device.
@MainActor
final class WebcamPreviewPanel: NSObject {
    static let shared = WebcamPreviewPanel()

    private var panel: NSPanel?
    private var session: AVCaptureSession?
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private(set) var isVisible = false

    /// Shows the preview for `deviceID` (nil = system default). Safe to call repeatedly.
    func show(deviceID: String?) {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return }
        if isVisible, session != nil { return }

        let session = AVCaptureSession()
        session.beginConfiguration()
        session.sessionPreset = .medium
        guard let device = DeviceEnumerator.camera(id: deviceID)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            session.commitConfiguration()
            return
        }
        session.addInput(input)
        session.commitConfiguration()

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        // Selfie-style, matching how the overlay is composited by default.
        layer.connection?.automaticallyAdjustsVideoMirroring = false
        layer.connection?.isVideoMirrored = true

        let size = NSSize(width: 200, height: 150)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        // The preview must not appear in the recording it is previewing.
        panel.sharingType = .none

        let host = RoundedPreviewView(frame: NSRect(origin: .zero, size: size))
        host.wantsLayer = true
        layer.frame = host.bounds
        layer.cornerRadius = 12
        layer.masksToBounds = true
        host.layer?.addSublayer(layer)
        host.previewLayer = layer
        panel.contentView = host

        // Bottom-right of the main screen, inset — out of the way of most content.
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: f.maxX - size.width - 24, y: f.minY + 24))
        }
        panel.orderFrontRegardless()

        self.panel = panel
        self.session = session
        self.previewLayer = layer
        isVisible = true

        // startRunning blocks; keep it off the main thread.
        Task.detached { session.startRunning() }
    }

    func hide() {
        session?.stopRunning()
        session = nil
        previewLayer = nil
        panel?.orderOut(nil)
        panel = nil
        isVisible = false
    }

    /// Keeps the preview layer sized to the panel as it is dragged or resized.
    private final class RoundedPreviewView: NSView {
        weak var previewLayer: AVCaptureVideoPreviewLayer?
        override func layout() {
            super.layout()
            previewLayer?.frame = bounds
        }
    }
}
