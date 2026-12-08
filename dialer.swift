// Phone window: search your phone's contacts or type a number, and call through the phone.
// Contacts are read from the phone when the window opens and kept in memory only.
import SwiftUI
import AppKit

struct Contact: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let number: String
}

final class DialerModel: ObservableObject {
    @Published var query = ""
    @Published var contacts: [Contact] = []
    @Published var loading = false
    @Published var denied = false

    var matches: [Contact] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return Array(contacts.prefix(60)) }
        let digits = q.filter(\.isNumber)
        return contacts.filter {
            $0.name.localizedCaseInsensitiveContains(q) || (!digits.isEmpty && $0.number.filter(\.isNumber).contains(digits))
        }.prefix(60).map { $0 }
    }
}

struct DialerView: View {
    @ObservedObject var model: DialerModel
    var call: (String) -> Void

    private let keys: [[(String, String)]] = [
        [("1", ""), ("2", "ABC"), ("3", "DEF")],
        [("4", "GHI"), ("5", "JKL"), ("6", "MNO")],
        [("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ")],
        [("*", ""), ("0", "+"), ("#", "")],
    ]

    private var isNumber: Bool {
        let q = model.query.trimmingCharacters(in: .whitespaces)
        return !q.isEmpty && q.allSatisfy { "+0123456789*# -()".contains($0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Name or number", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .onSubmit { if isNumber { call(model.query) } else if let c = model.matches.first { call(c.number) } }
                if !model.query.isEmpty {
                    Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain)
                }
            }
            .padding(10)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding([.horizontal, .top], 14)

            if model.denied {
                Text("Your phone isn't sharing contacts. Some phones need an extra switch in Developer options (on Xiaomi: USB debugging (Security settings)).")
                    .font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 18).padding(.top, 8)
            }
            if isNumber || model.query.isEmpty && model.contacts.isEmpty {
                keypad.padding(.top, 10)
            } else {
                List(model.matches) { c in
                    HStack(spacing: 10) {
                        ZStack {
                            Circle().fill(LinearGradient(colors: [Color(white: 0.62), Color(white: 0.45)], startPoint: .top, endPoint: .bottom))
                            Text(String(c.name.prefix(1)).uppercased()).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                        }
                        .frame(width: 30, height: 30)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(c.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                            Text(c.number).font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button { call(c.number) } label: {
                            Image(systemName: "phone.fill").font(.system(size: 12)).foregroundStyle(.white)
                                .frame(width: 26, height: 26).background(Color.green, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Call")
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { call(c.number) }
                }
                .listStyle(.plain)
                .overlay { if model.loading && model.contacts.isEmpty { ProgressView() } }
            }
        }
        .frame(width: 300, height: 470)
    }

    private var keypad: some View {
        VStack(spacing: 12) {
            ForEach(0 ..< keys.count, id: \.self) { r in
                HStack(spacing: 18) {
                    ForEach(0 ..< 3, id: \.self) { c in
                        let k = keys[r][c]
                        Button { model.query += k.0 } label: {
                            VStack(spacing: 0) {
                                Text(k.0).font(.system(size: 24, weight: .regular))
                                Text(k.1).font(.system(size: 8, weight: .semibold)).foregroundStyle(.secondary).frame(height: 10)
                            }
                            .frame(width: 64, height: 64)
                            .background(Color.secondary.opacity(0.14), in: Circle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            HStack(spacing: 18) {
                Color.clear.frame(width: 64, height: 64)
                Button { call(model.query) } label: {
                    Image(systemName: "phone.fill").font(.system(size: 24)).foregroundStyle(.white)
                        .frame(width: 64, height: 64).background(Color.green, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(!isNumber)
                Button { if !model.query.isEmpty { model.query.removeLast() } } label: {
                    Image(systemName: "delete.left").font(.system(size: 20)).foregroundStyle(.secondary).frame(width: 64, height: 64)
                }
                .buttonStyle(.plain)
                .opacity(model.query.isEmpty ? 0 : 1)
            }
        }
    }
}

final class DialerWindow: NSObject, NSWindowDelegate {
    let model = DialerModel()
    private var window: NSWindow?

    func show(call: @escaping (String) -> Void) {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 470),
                             styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true
            w.title = "Phone"
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.contentView = NSHostingView(rootView: DialerView(model: model, call: { [weak self] n in
                self?.window?.close()
                call(n)
            }))
            w.center()
            window = w
        }
        model.query = ""
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    // Forget the contact list when the window closes; it's only read from the phone while you need it.
    func windowWillClose(_ notification: Notification) {
        model.contacts = []
    }
}
