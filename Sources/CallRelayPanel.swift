import AppKit
import SwiftUI

/// Floating non-activating call card for 通话接力 (always-on-top, appears on a
/// detected call window and hides after the call ends or the toggle is switched off).
///
/// UI references vivo Office Suite's call relay card:
/// - large rounded card with material background and shadow
/// - prominent status pill (dot + title) at the top
/// - primary answer/hangup buttons side by side, large and high-contrast
/// - secondary mute / audio-route buttons below a divider
/// - connection & frame info at the bottom in small secondary text
final class CallRelayWindowController {
    static let shared = CallRelayWindowController()

    private var panel: NSPanel?

    func show(model: AppModel) {
        if panel == nil {
            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 360, height: 430),
                styleMask: [.nonactivatingPanel, .borderless],
                backing: .buffered,
                defer: false
            )
            p.title = ""
            p.level = .floating
            p.isFloatingPanel = true
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.isReleasedWhenClosed = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.isMovableByWindowBackground = true
            p.contentViewController = NSHostingController(rootView: CallRelayCardView(model: model))
            if let sf = NSScreen.main?.visibleFrame {
                p.setFrameOrigin(NSPoint(x: sf.maxX - p.frame.width - 36,
                                         y: sf.maxY - p.frame.height - 64))
            }
            panel = p
        }
        panel?.orderFront(nil)
    }

    func hide() {
        panel?.orderOut(nil)
    }
}

private struct CallRelayCardView: View {
    @ObservedObject var model: AppModel

    private var phaseTitle: String {
        switch model.callRelayPhase {
        case "ringing": return L("Incoming call ringing")
        case "active": return L("In call")
        case "ended": return L("Call ended")
        default: return L("Call relay standby")
        }
    }

    private var dotColor: Color {
        switch model.callRelayPhase {
        case "ringing": return .orange
        case "active": return .green
        case "ended": return .secondary
        default: return .gray
        }
    }

    private var linkLine: String {
        let ctrl: String
        if model.callRelayControlReady {
            ctrl = L("Control connected")
        } else if model.callRelayWssConnecting {
            ctrl = L("Connecting control…")
        } else {
            ctrl = L("Control not connected")
        }
        let audio = model.callRelayAudioActive ? L("Computer audio on") : L("Computer audio off")
        return "\(ctrl) · \(audio)"
    }

    var body: some View {
        VStack(spacing: 0) {
            // MARK: - Top status bar
            HStack(spacing: 10) {
                Circle().fill(dotColor)
                    .frame(width: 12, height: 12)
                    .accessibilityHidden(true)
                Text(phaseTitle)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Button {
                    CallRelayWindowController.shared.hide()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(L("Hide call card"))
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 16)

            Divider().padding(.horizontal, 16)

            // MARK: - Primary actions
            VStack(spacing: 12) {
                if model.callRelayPhase == "ringing" {
                    HStack(spacing: 12) {
                        Button {
                            model.callRelayAnswer()
                        } label: {
                            Label(L("Answer"), systemImage: "phone.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        .controlSize(.large)

                        Button {
                            model.callRelayHangup()
                        } label: {
                            Label(L("Reject"), systemImage: "phone.down.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.large)
                    }
                } else if model.callRelayPhase == "active" {
                    Button {
                        model.callRelayHangup()
                    } label: {
                        Label(L("Hang Up"), systemImage: "phone.down.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.large)
                } else if model.callRelayPhase == "ended" {
                    Text(L("Call ended"))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)

            Divider().padding(.horizontal, 16)

            // MARK: - Secondary actions
            HStack(spacing: 12) {
                Button {
                    model.callRelayToggleMute()
                } label: {
                    Label(
                        model.callRelayMuted ? L("Unmute Mic") : L("Mute Mic"),
                        systemImage: model.callRelayMuted ? "mic.slash.fill" : "mic.fill"
                    )
                    .font(.subheadline)
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.callRelayPhase != "ringing" && model.callRelayPhase != "active")

                Button {
                    model.callRelayToggleAudio()
                } label: {
                    Label(
                        model.callRelayAudioActive ? L("Audio → Phone") : L("Audio → Mac"),
                        systemImage: "speaker.wave.2.fill"
                    )
                    .font(.subheadline)
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.callRelayPhase != "ringing" && model.callRelayPhase != "active")
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)

            // MARK: - Connection & frame info
            VStack(alignment: .leading, spacing: 6) {
                Text(linkLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if model.callRelayCallState >= 0 {
                    Text(String(format: L("Call state %d"), model.callRelayCallState))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }

                Text(String(format: L("Frames — downlink %d, mic %d"),
                            model.callRelayRxFrames, model.callRelayMicFrames))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.bottom, 14)

            // MARK: - Mic permission notice
            if !model.callRelayMicAuthorized {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Text(L("Microphone permission not granted yet — voice from Mac won't be sent."))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Button(L("Open Settings")) {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .font(.caption2)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 14)
            }
        }
        .frame(width: 360)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.regularMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.16), radius: 24, x: 0, y: 12)
        .padding(6)
    }
}
