// Incoming-call banner in the style of a Mac receiving an iPhone call: top-right, frosted,
// caller name and initials, rings with the iPhone ringtone, Answer / Decline, then an in-call
// panel with a timer and End.
import SwiftUI
import AppKit

final class CallModel: ObservableObject {
    @Published var name = ""
    @Published var detail = ""
    @Published var active = false
    @Published var started = Date()
    @Published var shown = false
}

struct CallView: View {
    @ObservedObject var model: CallModel
    var answer: () -> Void
    var decline: () -> Void

    private var initials: String {
        let words = model.name.split(separator: " ").filter { $0.first?.isLetter == true }
        let s = words.prefix(2).compactMap { $0.first }.map(String.init).joined()
        return s.isEmpty ? "" : s.uppercased()
    }

    private func round(_ symbol: String, _ color: Color, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(color, in: Circle())
        }
        .buttonStyle(.plain)
        .help(label)
    }

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(LinearGradient(colors: [Color(white: 0.62), Color(white: 0.45)], startPoint: .top, endPoint: .bottom))
                if initials.isEmpty {
                    Image(systemName: "person.fill").font(.system(size: 20)).foregroundStyle(.white)
                } else {
                    Text(initials).font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                }
            }
            .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                if model.active {
                    TimelineView(.periodic(from: model.started, by: 1)) { ctx in
                        let t = Int(ctx.date.timeIntervalSince(model.started))
                        Text(String(format: "%d:%02d", t / 60, t % 60)).monospacedDigit()
                    }
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                } else {
                    Text(model.detail).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if model.active {
                round("phone.down.fill", .red, "End", decline)
            } else {
                round("phone.down.fill", .red, "Decline", decline)
                round("phone.fill", .green, "Answer", answer)
            }
        }
        .padding(.horizontal, 14)
        .frame(width: 360, height: 72)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .opacity(model.shown ? 1 : 0)
        .offset(y: model.shown ? 0 : -12)
        .animation(.spring(response: 0.4, dampingFraction: 0.82), value: model.shown)
        .animation(.easeOut(duration: 0.2), value: model.active)
    }
}

final class CallPanel {
    let model = CallModel()
    private var panel: NSPanel?
    private var ringtone: NSSound?
    var onAnswer: (() -> Void)?
    var onDecline: (() -> Void)?

    private func build() -> NSPanel {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 376, height: 88),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        let view = CallView(model: model,
                            answer: { [weak self] in self?.onAnswer?() },
                            decline: { [weak self] in self?.onDecline?() })
        p.contentView = NSHostingView(rootView: view.padding(8))
        return p
    }

    private func place(_ p: NSPanel) {
        let vf = NSScreen.main?.visibleFrame ?? NSScreen.screens.first?.visibleFrame ?? .zero
        p.setFrameOrigin(NSPoint(x: vf.maxX - p.frame.width - 8, y: vf.maxY - p.frame.height - 4))
    }

    func ring(name: String, detail: String, sound: Bool) {
        if panel == nil { panel = build() }
        guard let p = panel else { return }
        model.name = name
        model.detail = detail
        model.active = false
        place(p)
        p.orderFrontRegardless()
        DispatchQueue.main.async { self.model.shown = true }
        stopRing()
        if sound {
            let tone = "/System/Library/PrivateFrameworks/ToneLibrary.framework/Versions/A/Resources/Ringtones/Reflection.m4r"
            ringtone = NSSound(contentsOfFile: tone, byReference: true) ?? NSSound(named: "Glass")
            ringtone?.loops = true
            ringtone?.play()
        }
    }

    func inCall(name: String) {
        stopRing()
        if panel == nil { panel = build() }
        guard let p = panel else { return }
        if !model.active { model.started = Date() }
        if !name.isEmpty { model.name = name }
        model.active = true
        if !p.isVisible { place(p); p.orderFrontRegardless(); DispatchQueue.main.async { self.model.shown = true } }
    }

    func dismiss() {
        stopRing()
        model.shown = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, !self.model.shown else { return }
            self.panel?.orderOut(nil)
            self.model.active = false
        }
    }

    func stopRing() { ringtone?.stop(); ringtone = nil }
}
