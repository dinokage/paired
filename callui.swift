// Incoming-call banner in the style of a Mac receiving an iPhone call (macOS 26): a Liquid Glass banner at the
// top right with the caller's photo or initials, name, number type and number, round Decline / Accept buttons,
// the iPhone ringtone, then an in-call banner with a timer and End.
import SwiftUI
import AppKit

final class CallModel: ObservableObject {
    @Published var name = ""
    @Published var detail = ""          // e.g. "mobile  +91 98765 43210", or "Incoming call"
    @Published var photo: NSImage?
    @Published var device = ""          // the phone's name, shown in the header like "Phone · Asha's phone"
    @Published var active = false
    @Published var outgoing = false     // you're calling: "Calling…" until they answer
    @Published var started = Date()
    @Published var shown = false
}

struct CallView: View {
    @ObservedObject var model: CallModel
    var answer: () -> Void
    var decline: () -> Void
    var open: () -> Void = {}
    var drag: (CGSize) -> Void = { _ in }       // move the banner out of the way
    var dragEnded: () -> Void = {}

    private var initials: String {
        let words = model.name.split(separator: " ").filter { $0.first?.isLetter == true }
        return words.prefix(2).compactMap { $0.first }.map(String.init).joined().uppercased()
    }

    private var avatar: some View {
        ZStack {
            if let photo = model.photo {
                Image(nsImage: photo).resizable().scaledToFill()
            } else {
                // Contacts-style monogram: soft grey gradient, white initials (or a person glyph for numbers).
                LinearGradient(colors: [Color(white: 0.66), Color(white: 0.50)], startPoint: .top, endPoint: .bottom)
                if initials.isEmpty {
                    Image(systemName: "person.fill").font(.system(size: 19, weight: .medium)).foregroundStyle(.white)
                        .offset(y: 1)
                } else {
                    Text(initials).font(.system(size: 16, weight: .semibold, design: .rounded)).foregroundStyle(.white)
                }
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(Circle())
    }

    // Wide pill buttons on their own row, like the current macOS / iOS call notifications.
    private func pill(_ symbol: String, _ title: String, _ color: Color, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
                Text(title).font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .background(color, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(PressScale())
        .accessibilityLabel(title)
    }

    // macOS notification header: app icon, app name, source.
    private var header: some View {
        HStack(spacing: 5) {
            Image(systemName: "phone.fill")
                .font(.system(size: 7.5, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 14, height: 14)
                .background(LinearGradient(colors: [Color(red: 0.37, green: 0.87, blue: 0.45), Color(red: 0.16, green: 0.72, blue: 0.29)],
                                           startPoint: .top, endPoint: .bottom),
                            in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
            Text(model.device.isEmpty ? "Phone" : "Phone · \(model.device)")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
    }

    private static let red = Color(red: 1, green: 0.23, blue: 0.19)
    private static let green = Color(red: 0.2, green: 0.78, blue: 0.35)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            HStack(spacing: 11) {
                avatar
                info
            }
            HStack(spacing: 8) {
                if model.active || model.outgoing {
                    pill("phone.down.fill", "End", Self.red, decline)
                } else {
                    pill("phone.down.fill", "Decline", Self.red, decline)
                    pill("phone.fill", "Accept", Self.green, answer)
                }
            }
        }
        .padding(12)
        .frame(width: 344)
        .modifier(GlassBanner())
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        // Drag anywhere on the banner to move it; a click (no drag) opens the phone.
        .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { drag($0.translation) }
            .onEnded { _ in dragEnded() })
        .onTapGesture { open() }
        .opacity(model.shown ? 1 : 0)
        .scaleEffect(model.shown ? 1 : 0.96, anchor: .topTrailing)
        .offset(x: model.shown ? 0 : 36)
        .animation(.spring(response: 0.42, dampingFraction: 0.86), value: model.shown)
        .animation(.spring(response: 0.3, dampingFraction: 0.9), value: model.active)
    }

    private var info: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(model.name)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1).truncationMode(.tail)
            Group {
                if model.active {
                    TimelineView(.periodic(from: model.started, by: 1)) { ctx in
                        let t = max(0, Int(ctx.date.timeIntervalSince(model.started)))
                        Text(t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
                                       : String(format: "%d:%02d", t / 60, t % 60))
                            .monospacedDigit()
                    }
                } else {
                    Text(model.detail).lineLimit(1).truncationMode(.middle)
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// Liquid Glass on macOS 26 and later, the classic notification material before that.
private struct GlassBanner: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: .rect(cornerRadius: 22, style: .continuous))
        } else {
            content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }
}

// Buttons dip slightly when pressed, like system controls.
private struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .brightness(configuration.isPressed ? -0.06 : 0)
            .animation(.spring(response: 0.2, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

final class CallPanel {
    let model = CallModel()
    private var panel: NSPanel?
    private var ringtone: NSSound?
    var onAnswer: (() -> Void)?
    var onDecline: (() -> Void)?
    var onOpen: (() -> Void)?

    private func build() -> NSPanel {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 376, height: 172),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.isMovableByWindowBackground = false   // moved by the drag gesture, so clicks and drags don't fight
        p.hidesOnDeactivate = false
        let view = CallView(model: model,
                            answer: { [weak self] in self?.onAnswer?() },
                            decline: { [weak self] in self?.onDecline?() },
                            open: { [weak self] in self?.onOpen?() },
                            drag: { [weak self] t in self?.dragged(t) },
                            dragEnded: { [weak self] in self?.dragFinished() })
        p.contentView = NSHostingView(rootView: view.padding(16))
        return p
    }

    // Where macOS shows notification banners (top right, under the menu bar), or wherever you last dragged it.
    private func place(_ p: NSPanel) {
        let vf = NSScreen.main?.visibleFrame ?? NSScreen.screens.first?.visibleFrame ?? .zero
        let d = UserDefaults.standard
        if let x = d.object(forKey: "callBannerX") as? Double, let y = d.object(forKey: "callBannerY") as? Double,
           NSScreen.screens.contains(where: { $0.visibleFrame.insetBy(dx: -40, dy: -40).contains(NSPoint(x: x + 40, y: y + 40)) }) {
            p.setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            p.setFrameOrigin(NSPoint(x: vf.maxX - p.frame.width + 4, y: vf.maxY - p.frame.height + 12))
        }
    }

    // Follows the mouse's screen position (the gesture's own translation shifts as the window moves).
    private var dragStart: (window: NSPoint, mouse: NSPoint)?
    private func dragged(_ t: CGSize) {
        guard let p = panel else { return }
        let m = NSEvent.mouseLocation
        if dragStart == nil { dragStart = (p.frame.origin, m) }
        guard let s = dragStart else { return }
        p.setFrameOrigin(NSPoint(x: s.window.x + m.x - s.mouse.x, y: s.window.y + m.y - s.mouse.y))
    }
    private func dragFinished() {
        dragStart = nil
        guard let o = panel?.frame.origin else { return }
        UserDefaults.standard.set(Double(o.x), forKey: "callBannerX")
        UserDefaults.standard.set(Double(o.y), forKey: "callBannerY")
    }

    func ring(name: String, detail: String, device: String = "", photo: NSImage? = nil, sound: Bool) {
        if panel == nil { panel = build() }
        guard let p = panel else { return }
        model.name = name
        model.detail = detail
        model.photo = photo
        model.device = device
        model.active = false
        model.outgoing = false
        place(p)
        p.orderFrontRegardless()
        DispatchQueue.main.async { self.model.shown = true }
        stopRing()
        if sound {
            // "Opening": Apple's default ringtone on iPhone and for calls on the Mac.
            let tones = "/System/Library/PrivateFrameworks/ToneLibrary.framework/Versions/A/Resources/Ringtones/"
            ringtone = NSSound(contentsOfFile: tones + "Opening.m4r", byReference: true)
                ?? NSSound(contentsOfFile: tones + "Reflection.m4r", byReference: true) ?? NSSound(named: "Glass")
            ringtone?.loops = true
            ringtone?.play()
        }
    }

    func update(photo: NSImage?) { if let photo { model.photo = photo } }

    // An outgoing call that hasn't been answered yet: "Calling…", End, no timer, no ringtone.
    func calling(name: String, detail: String, device: String) {
        stopRing()
        if panel == nil { panel = build() }
        guard let p = panel else { return }
        model.name = name
        model.detail = "Calling…"
        model.device = device
        model.active = false
        model.outgoing = true
        if !p.isVisible { place(p); p.orderFrontRegardless(); DispatchQueue.main.async { self.model.shown = true } }
    }

    func inCall(name: String, detail: String? = nil, photo: NSImage? = nil) {
        stopRing()
        if panel == nil { panel = build() }
        guard let p = panel else { return }
        if !model.active { model.started = Date() }
        model.outgoing = false
        if !name.isEmpty { model.name = name }
        if let detail { model.detail = detail }
        if let photo { model.photo = photo }
        model.active = true
        if !p.isVisible { place(p); p.orderFrontRegardless(); DispatchQueue.main.async { self.model.shown = true } }
    }

    func dismiss() {
        stopRing()
        model.shown = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, !self.model.shown else { return }
            self.panel?.orderOut(nil)
            self.model.active = false
            self.model.outgoing = false
            self.model.photo = nil
        }
    }

    func stopRing() { ringtone?.stop(); ringtone = nil }
}
