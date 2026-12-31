import AppKit
import SwiftUI

/// Floating non-activating call card for 通话接力 (always-on-top, appears on a
/// detected call window and hides after the call ends or the toggle is switched off).
final class CallRelayWindowController {
    static let shared = CallRelayWindowController()

    private var panel: NSPanel?

    func show(model: AppModel) {
        if panel == nil {
            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 320, height: 190),
                styleMask: [.titled, .closable, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.title = L("Call Relay")
            p.level = .floating
            p.isFloatingPanel = true
            p.hidesOnDeactivate = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.isReleasedWhenClosed = false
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
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle().fill(dotColor).frame(width: 10, height: 10)
                Text(phaseTitle).font(.headline)
                Spacer()
                if model.callRelayCallState >= 0 {
                    Text("callState \(model.callRelayCallState)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            Text(linkLine)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(String(format: L("Frames — downlink %d, mic %d"),
                        model.callRelayRxFrames, model.callRelayMicFrames))
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Button {
                    model.callRelayAnswer()
                } label: {
                    Label(L("Answer"), systemImage: "phone.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(model.callRelayPhase != "ringing")

                Button {
                    model.callRelayHangup()
                } label: {
                    Label(model.callRelayPhase == "ringing" ? L("Reject") : L("Hang Up"),
                          systemImage: "phone.down.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .disabled(model.callRelayPhase != "ringing" && model.callRelayPhase != "active")
            }

            HStack(spacing: 8) {
                Button(model.callRelayMuted ? L("Unmute Mic") : L("Mute Mic")) {
                    model.callRelayToggleMute()
                }
                .disabled(model.callRelayPhase != "ringing" && model.callRelayPhase != "active")

                Button(model.callRelayAudioActive ? L("Audio → Phone") : L("Audio → Mac")) {
                    model.callRelayToggleAudio()
                }
            }

            if !CallMicCapture.isMicAuthorized() {
                HStack(spacing: 6) {
                    Text(L("Microphone permission not granted yet — voice from Mac won't be sent."))
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Button(L("Open Settings")) {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
                    }
                    .font(.caption2)
                }
            }
        }
        .padding(14)
        .frame(width: 320)
    }
}
