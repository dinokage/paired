// Paired: an iPhone Mirroring-style window for an Android phone, plus Continuity-style features.
// Talks to the scrcpy server (installed by Homebrew) directly, so the window can be
// borderless with rounded corners. Protocol: scrcpy doc/develop.md, matching server version.
import SwiftUI
import AppKit
import CryptoKit
import AVFoundation
import CoreMedia
import UserNotifications

let ADB = "/opt/homebrew/bin/adb"
let SERVER_JAR = "/opt/homebrew/share/scrcpy/scrcpy-server"

// MARK: - Shared state for the SwiftUI parts

final class Model: ObservableObject {
    @Published var name = UserDefaults.standard.string(forKey: "name") ?? "Phone"
    @Published var status = "Looking for your phone…"
    @Published var shown = false
    @Published var toolbar = false
}

// MARK: - Splash card

struct Splash: View {
    @ObservedObject var model: Model
    var body: some View {
        VStack(spacing: 22) {
            ZStack(alignment: .top) {
                RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Color.primary.opacity(0.9))
                    .frame(width: 92, height: 188)
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .fill(LinearGradient(colors: [.indigo, .blue, .teal], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 82, height: 178).padding(.top, 5).opacity(model.shown ? 1 : 0)
                    .animation(.easeIn(duration: 0.6).delay(0.35), value: model.shown)
                Circle().fill(.black).frame(width: 8, height: 8).padding(.top, 11)
            }
            .scaleEffect(model.shown ? 1 : 0.82)
            VStack(spacing: 6) {
                Text(model.name).font(.system(size: 20, weight: .semibold))
                Text(model.status).font(.system(size: 13)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(width: 300, height: 380)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .opacity(model.shown ? 1 : 0)
        .animation(.spring(response: 0.55, dampingFraction: 0.78), value: model.shown)
        .onAppear { DispatchQueue.main.async { model.shown = true } }
    }
}

// MARK: - Hover title bar (like iPhone Mirroring's)

struct TitleBar: View {
    @ObservedObject var model: Model
    var close: () -> Void
    var home: () -> Void
    var recents: () -> Void
    var apps: () -> Void
    var notifications: () -> Void
    var body: some View {
        HStack(spacing: 14) {
            Button(action: close) { Image(systemName: "xmark") }.help("Close")
            Spacer(minLength: 0)
            Text(model.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            Spacer(minLength: 0)
            Button(action: notifications) { Image(systemName: "bell") }.help("Notifications  ⌘4")
            Button(action: home) { Image(systemName: "circle") }.help("Home  ⌘1")
            Button(action: apps) { Image(systemName: "square.grid.2x2") }.help("All apps  ⌘3")
            Button(action: recents) { Image(systemName: "square.on.square") }.help("Recent apps  ⌘2")
        }
        .buttonStyle(.plain)
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .frame(height: 30)
        .background(.regularMaterial, in: Capsule())
        .opacity(model.toolbar ? 1 : 0)
        .animation(.easeOut(duration: 0.2), value: model.toolbar)
    }
}

// MARK: - Sockets

final class Conn {
    let fd: Int32
    init?(port: UInt16) {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        if fd < 0 { return nil }
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if r != 0 { close(fd); return nil }
    }
    func read(_ n: Int) -> Data? {
        var buf = Data(count: n)
        var got = 0
        let ok = buf.withUnsafeMutableBytes { p -> Bool in
            while got < n {
                let r = recv(fd, p.baseAddress! + got, n - got, 0)
                if r <= 0 { return false }
                got += r
            }
            return true
        }
        return ok ? buf : nil
    }
    func write(_ d: Data) {
        d.withUnsafeBytes { p in
            var sent = 0
            while sent < d.count {
                let r = send(fd, p.baseAddress! + sent, d.count - sent, 0)
                if r <= 0 { return }
                sent += r
            }
        }
    }
    func shut() { shutdown(fd, SHUT_RDWR); close(fd) }
}

extension Data {
    func u32(_ o: Int) -> UInt32 { self[startIndex + o ..< startIndex + o + 4].reduce(0) { $0 << 8 | UInt32($1) } }
    func u64(_ o: Int) -> UInt64 { self[startIndex + o ..< startIndex + o + 8].reduce(0) { $0 << 8 | UInt64($1) } }
    mutating func put<T: FixedWidthInteger>(_ v: T) { Swift.withUnsafeBytes(of: v.bigEndian) { append(contentsOf: $0) } }
}

// MARK: - Video: H.264 Annex B -> AVSampleBufferDisplayLayer

final class Video {
    let layer = AVSampleBufferDisplayLayer()
    private var format: CMVideoFormatDescription?
    private var sps = Data(), pps = Data()

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
    }

    static func nals(_ d: Data) -> [Data] {
        let b = [UInt8](d)
        var starts: [(Int, Int)] = []   // (start code index, payload index)
        var i = 0
        while i + 3 <= b.count {
            if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 {
                let s = (i > 0 && b[i - 1] == 0) ? i - 1 : i
                starts.append((s, i + 3)); i += 3
            } else { i += 1 }
        }
        if starts.isEmpty { return d.isEmpty ? [] : [d] }
        return starts.enumerated().map { k, s in
            let end = k + 1 < starts.count ? starts[k + 1].0 : b.count
            return Data(b[s.1 ..< end])
        }
    }

    func packet(_ data: Data, config: Bool) {
        var avcc = Data()
        for n in Video.nals(data) where !n.isEmpty {
            switch n[n.startIndex] & 0x1f {
            case 7: sps = n
            case 8: pps = n
            default:
                avcc.put(UInt32(n.count)); avcc.append(n)
            }
        }
        if !sps.isEmpty && !pps.isEmpty {
            var f: CMVideoFormatDescription?
            sps.withUnsafeBytes { s in pps.withUnsafeBytes { p in
                let ptrs = [s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [sps.count, pps.count]
                _ = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2,
                    parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &f)
            } }
            if let f { format = f }
            sps = Data(); pps = Data()
        }
        guard !config, !avcc.isEmpty, let format else { return }
        var block: CMBlockBuffer?
        let len = avcc.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: len, blockAllocator: nil,
                customBlockSource: nil, offsetToData: 0, dataLength: len, flags: kCMBlockBufferAssureMemoryNowFlag,
                blockBufferOut: &block) == noErr, let block else { return }
        avcc.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: len) }
        var sample: CMSampleBuffer?
        var size = len
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size,
                sampleBufferOut: &sample) == noErr, let sample else { return }
        if let att = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(att) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(att, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        DispatchQueue.main.async {
            if self.layer.status == .failed { self.layer.flush() }
            self.layer.enqueue(sample)
        }
    }
}

// MARK: - Audio: raw 48 kHz stereo s16 -> AVAudioEngine

final class Audio {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    private var queued = 0
    private let lock = NSLock()
    private(set) var heard = false   // any non-silent audio received (some phones only give silence for calls)
    // Over wireless the phone sends AAC (~128 kbit/s) instead of raw PCM (~1.5 Mbit/s), leaving the link to video.
    private let aacFormat: AVAudioFormat? = {
        var d = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0,
                                            mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &d)
    }()
    private var aac: AVAudioConverter?

    init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try? engine.start()
        player.play()
    }

    // AAC: the config packet carries the AudioSpecificConfig.
    func aacConfig(_ asc: Data) {
        guard let f = aacFormat, let c = AVAudioConverter(from: f, to: format) else { return }
        c.magicCookie = asc
        aac = c
    }

    func aacPacket(_ d: Data) {
        guard let c = aac, let f = aacFormat, !d.isEmpty else { return }
        lock.lock(); let backlog = queued; lock.unlock()
        if backlog > 8 { return }
        let input = AVAudioCompressedBuffer(format: f, packetCapacity: 1, maximumPacketSize: d.count)
        d.withUnsafeBytes { input.data.copyMemory(from: $0.baseAddress!, byteCount: d.count) }
        input.byteLength = UInt32(d.count)
        input.packetCount = 1
        input.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(d.count))
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048) else { return }
        var given = false, err: NSError?
        c.convert(to: out, error: &err) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true; status.pointee = .haveData; return input
        }
        guard out.frameLength > 0 else { return }
        if !heard, let l = out.floatChannelData?[0], (0 ..< Int(out.frameLength)).contains(where: { abs(l[$0]) > 0.0003 }) { heard = true; clog("audio: AAC decoding, sound received") }
        schedule(out)
    }

    private func schedule(_ buf: AVAudioPCMBuffer) {
        lock.lock(); queued += 1; lock.unlock()
        player.scheduleBuffer(buf) { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.queued -= 1; self.lock.unlock()
        }
    }

    func packet(_ d: Data) {
        let frames = d.count / 4
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        lock.lock(); let backlog = queued; lock.unlock()
        if backlog > 8 { return }  // keep latency low: drop if the Mac falls behind
        buf.frameLength = AVAudioFrameCount(frames)
        let l = buf.floatChannelData![0], r = buf.floatChannelData![1]
        d.withUnsafeBytes { p in
            let s = p.bindMemory(to: Int16.self)
            if !heard, s.contains(where: { abs(Int32(Int16(littleEndian: $0))) > 8 }) { heard = true }
            for i in 0 ..< frames {
                l[i] = Float(Int16(littleEndian: s[2 * i])) / 32768
                r[i] = Float(Int16(littleEndian: s[2 * i + 1])) / 32768
            }
        }
        schedule(buf)
    }
    func stop() { player.stop(); engine.stop() }
}

// MARK: - Phone session (server + sockets + control)

final class Session {
    let serial: String
    let video = Video()
    var audio: Audio?
    private var videoConn: Conn?, audioConn: Conn?, controlConn: Conn?
    private var server: Process?
    private let port = UInt16.random(in: 27200 ... 27999)
    private let scid = UInt32.random(in: 1 ... 0x7fff_ffff)
    private let controlQueue = DispatchQueue(label: "control")
    var size = CGSize(width: 1080, height: 2400)
    var onSize: ((CGSize) -> Void)?
    var onFirstFrame: (() -> Void)?
    var onEnd: (() -> Void)?
    var onClipboard: ((String) -> Void)?
    private var ended = false

    let wireless: Bool
    let controlOnly: Bool
    let audioSource: String?   // audio-only session, e.g. "voice-call-downlink" for phone calls
    init(serial: String, wireless: Bool, controlOnly: Bool = false, audioSource: String? = nil) {
        self.serial = serial; self.wireless = wireless; self.controlOnly = controlOnly; self.audioSource = audioSource
    }

    // Every phone command gets a time limit: if the phone drops off mid-command, adb can otherwise hang
    // forever and silently stall notifications, calls or reconnecting.
    static func adb(_ args: [String], timeout: TimeInterval = 20) -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: ADB)
        p.arguments = args
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let kill = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: kill)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        kill.cancel()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Round trip to the phone: tells the same Wi-Fi apart from a link across the internet.
    static func slowLink(_ serial: String) -> Bool {
        let host = serial.split(separator: ":").first.map(String.init) ?? serial
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/sbin/ping")
        p.arguments = ["-c", "5", "-i", "0.2", "-t", "3", host]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        let s = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        // "round-trip min/avg/max/stddev = 2.7/24.9/121.1/34.4 ms"
        guard let stats = s.split(separator: "\n").last(where: { $0.contains("min/avg") }),
              let nums = stats.split(separator: "=").last?.split(separator: "/"), nums.count > 1,
              let best = Double(nums[0].trimmingCharacters(in: .whitespaces)) else { return false }
        // The fastest ping, not the average: an idle phone's Wi-Fi power saving inflates the average even on the
        // same network (~5-10 ms best), while across the internet even the best is 30 ms+.
        return best > 25
    }

    // Your own online Android devices on Tailscale (same account as this Mac), for when the phone's
    // Tailscale address changes. Callers must still check the hardware serial before trusting one.
    static func tailscalePhones() -> [String] {
        let cli = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
        guard FileManager.default.isExecutableFile(atPath: cli) else { return [] }
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: cli)
        p.arguments = ["status", "--json"]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let me = (j["Self"] as? [String: Any])?["UserID"] as? NSNumber,
              let peers = j["Peer"] as? [String: [String: Any]] else { return [] }
        return peers.values.compactMap { peer in
            guard (peer["OS"] as? String) == "android", (peer["Online"] as? Bool) == true,
                  (peer["UserID"] as? NSNumber) == me, let ip = (peer["TailscaleIPs"] as? [String])?.first(where: { $0.hasPrefix("100.") })
            else { return nil }
            return ip
        }
    }

    // Connect to a wireless address and make sure it's the same phone we've paired with before.
    static func connectVerified(_ ip: String, known: [String]) -> String? {
        let serial = "\(ip):5555"
        // adb connect waits ~75 s on an address that's gone; check the port answers within 2 s first.
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        probe.arguments = ["-z", "-G", "2", ip, "5555"]
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        guard (try? probe.run()) != nil else { return nil }
        probe.waitUntilExit()
        guard probe.terminationStatus == 0 else { return nil }
        guard adb(["connect", serial]).contains("connected to"), adb(["-s", serial, "get-state"]) == "device" else {
            _ = adb(["disconnect", serial]); return nil
        }
        if !known.contains(ip) {
            let id = adb(["-s", serial, "shell", "getprop", "ro.serialno"])
            guard let saved = UserDefaults.standard.string(forKey: "phoneSerial"), !id.isEmpty, id == saved else {
                _ = adb(["disconnect", serial]); return nil
            }
        }
        return serial
    }

    static func md5(_ path: String) -> String {
        guard let d = FileManager.default.contents(atPath: path) else { return "" }
        return Insecure.MD5.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    static func serverVersion() -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/scrcpy")
        p.arguments = ["--version"]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let s = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return s.split(separator: " ").dropFirst().first.map(String.init) ?? ""
    }

    func start() throws {
        let version = Session.serverVersion()
        guard !version.isEmpty, FileManager.default.fileExists(atPath: SERVER_JAR) else {
            throw NSError(domain: "Paired", code: 1, userInfo: [NSLocalizedDescriptionKey: "scrcpy is not installed.\nRun: brew install scrcpy"])
        }
        let remote = "/data/local/tmp/paired-server.jar"
        // Only upload the phone-side server when it changed (saves seconds on slow links).
        let localSum = Session.md5(SERVER_JAR)
        let remoteSum = Session.adb(["-s", serial, "shell", "md5sum \(remote) 2>/dev/null"]).split(separator: " ").first.map(String.init) ?? ""
        if localSum.isEmpty || localSum != remoteSum {
            _ = Session.adb(["-s", serial, "push", SERVER_JAR, remote], timeout: 180)
        }
        let socketName = String(format: "scrcpy_%08x", scid)
        _ = Session.adb(["-s", serial, "forward", "tcp:\(port)", "localabstract:\(socketName)"])

        let p = Process()
        p.executableURL = URL(fileURLWithPath: ADB)
        var args = ["-s", serial, "shell", "CLASSPATH=\(remote)", "app_process", "/", "com.genymobile.scrcpy.Server", version,
                    String(format: "scid=%08x", scid), "log_level=info", "tunnel_forward=true", "clipboard_autosync=true"]
        if let src = audioSource {
            args += ["video=false", "control=false", "audio=true", "audio_codec=raw", "audio_source=\(src)", "power_on=false", "cleanup=false"]
        } else if controlOnly {
            // Just the control channel: no screen capture, and never wake the phone.
            args += ["video=false", "audio=false", "power_on=false", "cleanup=false"]
        } else {
            // Cable: full quality. Same Wi-Fi: lighter. Over the internet (e.g. phone on mobile data): lightest,
            // so frames stay small enough to arrive on time instead of piling up.
            let slow = wireless && Session.slowLink(serial)
            let (size, rate, fps) = !wireless ? (1920, 8_000_000, 60) : slow ? (960, 1_500_000, 30) : (1280, 4_000_000, 60)
            if slow { clog("slow link to phone: using the light stream") }
            args += ["video_codec=h264", "max_size=\(size)", "max_fps=\(fps)", "video_bit_rate=\(rate)", "audio=true",
                     wireless ? "audio_codec=aac" : "audio_codec=raw", "stay_awake=true"]
        }
        p.arguments = args
        let logName = audioSource != nil ? "Paired-call.log" : controlOnly ? "Paired-link.log" : "Paired.log"
        let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/" + logName)
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let log = try? FileHandle(forWritingTo: logURL)
        p.standardOutput = log ?? FileHandle.nullDevice
        p.standardError = log ?? FileHandle.nullDevice
        p.terminationHandler = { [weak self] _ in self?.end() }
        try p.run()
        server = p

        // The server needs a moment to listen; a forward tunnel accepts before that, so wait for the dummy byte.
        var first: Conn?
        for _ in 0 ..< 100 {
            if let c = Conn(port: port), c.read(1) != nil { first = c; break }
            usleep(100_000)
        }
        guard let v = first else { throw NSError(domain: "Paired", code: 2, userInfo: [NSLocalizedDescriptionKey: "Couldn't start mirroring.\nUnplug and replug your phone."]) }
        if audioSource != nil {
            guard v.read(64) != nil, let codec = v.read(4)?.u32(0) else { throw NSError(domain: "Paired", code: 3) }
            guard codec == 0x0072_6177 else {
                throw NSError(domain: "Paired", code: 5, userInfo: [NSLocalizedDescriptionKey: "Your phone doesn't allow call audio to be captured."])
            }
            audioConn = v
            audio = Audio()
            Thread { [weak self] in self?.audioLoop(v); self?.end() }.start()
            return
        }
        if controlOnly {
            guard v.read(64) != nil else { throw NSError(domain: "Paired", code: 3) }
            controlConn = v
            Thread { [weak self] in self?.deviceLoop(v); self?.end() }.start()
            return
        }
        videoConn = v
        audioConn = Conn(port: port)
        controlConn = Conn(port: port)
        guard let meta = v.read(64) else { throw NSError(domain: "Paired", code: 3) }
        _ = meta
        guard let codec = v.read(4)?.u32(0), codec > 1 else {
            throw NSError(domain: "Paired", code: 4, userInfo: [NSLocalizedDescriptionKey: "Your phone refused screen capture."])
        }
        if let a = audioConn, let ac = a.read(4)?.u32(0), ac == 0x0072_6177 || ac == 0x0061_6163 {   // "raw" / "aac"
            audio = Audio()
            let isAAC = ac == 0x0061_6163
            Thread { [weak self] in self?.audioLoop(a, aac: isAAC) }.start()
        }
        Thread { [weak self] in self?.videoLoop(v) }.start()
        if let c = controlConn { Thread { [weak self] in self?.deviceLoop(c) }.start() }
    }

    private func videoLoop(_ c: Conn) {
        var first = true
        while let h = c.read(12) {
            if h[h.startIndex] & 0x80 != 0 {
                let s = CGSize(width: Int(h.u32(4)), height: Int(h.u32(8)))
                size = s
                DispatchQueue.main.async { self.onSize?(s) }
                continue
            }
            let flags = h.u64(0)
            let len = Int(h.u32(8))
            guard let payload = c.read(len) else { break }
            let config = flags & (1 << 62) != 0
            video.packet(payload, config: config)
            if first && !config {
                first = false
                DispatchQueue.main.async { self.onFirstFrame?() }
            }
        }
        end()
    }

    private func audioLoop(_ c: Conn, aac: Bool = false) {
        while let h = c.read(12) {
            let len = Int(h.u32(8))
            guard let payload = c.read(len) else { break }
            let config = h.u64(0) & (1 << 62) != 0
            if aac {
                if config { audio?.aacConfig(payload) } else { audio?.aacPacket(payload) }
            } else if !config {
                audio?.packet(payload)
            }
        }
    }

    private func deviceLoop(_ c: Conn) {
        while let t = c.read(1) {
            switch t[t.startIndex] {
            case 0:
                guard let n = c.read(4)?.u32(0), let text = c.read(Int(n)) else { return }
                let s = String(decoding: text, as: UTF8.self)
                DispatchQueue.main.async { self.onClipboard?(s) }
            case 1: guard c.read(8) != nil else { return }
            case 2:
                guard c.read(2) != nil, let n = c.read(2) else { return }
                let len = Int(n[n.startIndex]) << 8 | Int(n[n.startIndex + 1])
                guard c.read(len) != nil else { return }
            default: return
            }
        }
    }

    private func end() {
        DispatchQueue.main.async {
            if self.ended { return }
            self.ended = true
            self.stop()
            self.onEnd?()
        }
    }

    func stop() {
        videoConn?.shut(); audioConn?.shut(); controlConn?.shut()
        videoConn = nil; audioConn = nil; controlConn = nil
        audio?.stop(); audio = nil
        if let s = server, s.isRunning { s.terminationHandler = nil; s.interrupt() }
        let serial = self.serial, port = self.port
        DispatchQueue.global().async { _ = Session.adb(["-s", serial, "forward", "--remove", "tcp:\(port)"]) }
    }

    // MARK: control messages (client -> phone)

    private func send(_ d: Data) { let c = controlConn; controlQueue.async { c?.write(d) } }

    private func position(_ p: CGPoint, into d: inout Data) {
        d.put(Int32(p.x.rounded())); d.put(Int32(p.y.rounded()))
        d.put(UInt16(size.width)); d.put(UInt16(size.height))
    }

    // action: 0 down, 1 up, 2 move.
    // id: UInt64.max is scrcpy's mouse pointer (a left click becomes a finger);
    // any other id is a plain finger, used for trackpad swipes and pinches.
    func touch(_ action: UInt8, at p: CGPoint, id: UInt64 = .max) {
        let mouse = id == .max
        var d = Data([2, action])
        d.put(id)
        position(p, into: &d)
        d.put(UInt16(action == 1 ? 0 : 0xffff))
        d.put(Int32(mouse && action != 2 ? 1 : 0))   // action button: primary
        d.put(Int32(mouse && action != 1 ? 1 : 0))   // buttons held
        send(d)
    }

    func scroll(at p: CGPoint, dx: CGFloat, dy: CGFloat) {
        func fixed(_ v: CGFloat) -> Int16 { Int16(max(-1, min(1, v / 16)) * 32767) }
        var d = Data([3])
        position(p, into: &d)
        d.put(fixed(dx)); d.put(fixed(dy))
        d.put(Int32(0))
        send(d)
    }

    func key(_ code: Int32, meta: Int32 = 0) {
        for action: UInt8 in [0, 1] {
            var d = Data([0, action])
            d.put(code); d.put(Int32(0)); d.put(meta)
            send(d)
        }
    }

    func text(_ s: String) {
        let b = Data(s.utf8)
        guard !b.isEmpty, b.count <= 300 else { return }
        var d = Data([1]); d.put(UInt32(b.count)); d.append(b)
        send(d)
    }

    func paste(_ s: String) { setClipboard(s, paste: true) }

    func setClipboard(_ s: String, paste: Bool) {
        let b = Data(s.utf8)
        guard b.count < 200_000 else { return }
        var d = Data([9]); d.put(UInt64(0)); d.append(paste ? 1 : 0); d.put(UInt32(b.count)); d.append(b)
        send(d)
    }

    func scanFile(_ path: String) {
        let b = Data(path.utf8)
        var d = Data([22]); d.put(UInt32(b.count)); d.append(b)
        send(d)
    }

    func startApp(_ package: String) {
        let b = Data(package.utf8)
        guard b.count < 256 else { return }
        var d = Data([16, UInt8(b.count)]); d.append(b)
        send(d)
    }

    func displayPower(_ on: Bool) { send(Data([10, on ? 1 : 0])) }

    func notifications() { send(Data([5])) }
    func quickSettings() { send(Data([6])) }

    // A real finger swipe, played out over `duration` seconds.
    func swipe(from a: CGPoint, to b: CGPoint, duration: Double = 0.22) {
        let id: UInt64 = 3, steps = 14
        DispatchQueue.global(qos: .userInteractive).async {
            self.touch(0, at: a, id: id)
            for i in 1 ... steps {
                usleep(useconds_t(duration / Double(steps) * 1_000_000))
                let t = CGFloat(i) / CGFloat(steps)
                self.touch(2, at: CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), id: id)
            }
            self.touch(1, at: b, id: id)
        }
    }

    // Home, then swipe up from mid-screen: opens the app list.
    func allApps() {
        key(3)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            let w = self.size.width, h = self.size.height
            self.swipe(from: CGPoint(x: w / 2, y: h * 0.70), to: CGPoint(x: w / 2, y: h * 0.25), duration: 0.3)
        }
    }
}

// MARK: - The mirror view (rounded phone screen) and window

final class ScreenView: NSView {
    var session: Session?
    private var down = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.black.cgColor
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    var onDrop: (([URL]) -> Void)?
    override func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation { .copy }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool {
        let urls = s.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if urls.isEmpty { return false }
        onDrop?(urls)
        return true
    }

    func attach(_ s: Session) {
        session = s
        s.video.layer.frame = bounds
        s.video.layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
        layer?.addSublayer(s.video.layer)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.width * 0.115
        session?.video.layer.frame = bounds
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func phonePoint(_ e: NSEvent) -> CGPoint {
        let p = convert(e.locationInWindow, from: nil)
        let s = session?.size ?? .zero
        let x = max(0, min(bounds.width, p.x)) / bounds.width * s.width
        let y = (bounds.height - max(0, min(bounds.height, p.y))) / bounds.height * s.height
        return CGPoint(x: x, y: y)
    }

    override func mouseDown(with e: NSEvent) { down = true; session?.touch(0, at: phonePoint(e)) }
    override func mouseDragged(with e: NSEvent) { if down { session?.touch(2, at: phonePoint(e)) } }
    override func mouseUp(with e: NSEvent) { if down { down = false; session?.touch(1, at: phonePoint(e)) } }
    override func rightMouseDown(with e: NSEvent) { session?.key(4) }   // back

    // Trackpad: two-finger scroll is sent as a real finger swipe, so content follows your
    // fingers and Android adds its own fling. A mouse wheel stays a wheel.
    private var swipe: CGPoint?
    private var swipeStart = CGPoint.zero
    private let swipeID: UInt64 = 2
    private var pinch: (center: CGPoint, gap: CGFloat)?
    private let pinchIDs: (UInt64, UInt64) = (10, 11)

    private var scale: CGFloat { (session?.size.height ?? bounds.height) / max(bounds.height, 1) }

    override func scrollWheel(with e: NSEvent) {
        guard let s = session else { return }
        if !e.hasPreciseScrollingDeltas {
            // Android: positive vscroll = content moves down; positive hscroll = content moves left
            s.scroll(at: phonePoint(e), dx: -e.scrollingDeltaX, dy: e.scrollingDeltaY)
            return
        }
        if !e.momentumPhase.isEmpty { return }   // the phone does its own momentum
        if e.phase.contains(.began) || (swipe == nil && e.phase.contains(.changed)) {
            if let p = swipe { s.touch(1, at: p, id: swipeID) }
            swipeStart = phonePoint(e)
            swipe = swipeStart
            s.touch(0, at: swipeStart, id: swipeID)
        }
        if e.phase.contains(.changed), var p = swipe {
            // macOS deltas already follow the user's scroll-direction setting:
            // positive = content moves down/right, which is a finger moving down/right.
            p.x += e.scrollingDeltaX * scale
            p.y += e.scrollingDeltaY * scale
            let size = s.size
            if p.x < 1 || p.y < 1 || p.x > size.width - 1 || p.y > size.height - 1 {
                // Ran off the screen: lift and put the finger back down to keep going.
                s.touch(1, at: swipe!, id: swipeID)
                p = swipeStart
                s.touch(0, at: p, id: swipeID)
            } else {
                s.touch(2, at: p, id: swipeID)
            }
            swipe = p
        }
        if e.phase.contains(.ended) || e.phase.contains(.cancelled), let p = swipe {
            s.touch(1, at: p, id: swipeID)
            swipe = nil
        }
    }

    // Trackpad pinch: two fingers spreading or closing around the pointer.
    private func pinchPoints() -> (CGPoint, CGPoint)? {
        guard let p = pinch else { return nil }
        return (CGPoint(x: p.center.x - p.gap, y: p.center.y), CGPoint(x: p.center.x + p.gap, y: p.center.y))
    }

    override func magnify(with e: NSEvent) {
        guard let s = session else { return }
        let w = s.size.width
        if e.phase.contains(.began) {
            var c = phonePoint(e)
            let gap = w * 0.12
            c.x = max(gap + 2, min(w - gap - 2, c.x))
            pinch = (c, gap)
            if let (a, b) = pinchPoints() { s.touch(0, at: a, id: pinchIDs.0); s.touch(0, at: b, id: pinchIDs.1) }
        } else if e.phase.contains(.changed), var p = pinch {
            p.gap = max(8, min(min(p.center.x, w - p.center.x) - 2, p.gap * (1 + e.magnification)))
            pinch = p
            if let (a, b) = pinchPoints() { s.touch(2, at: a, id: pinchIDs.0); s.touch(2, at: b, id: pinchIDs.1) }
        }
        if e.phase.contains(.ended) || e.phase.contains(.cancelled), let (a, b) = pinchPoints() {
            s.touch(1, at: b, id: pinchIDs.1); s.touch(1, at: a, id: pinchIDs.0)
            pinch = nil
        }
    }

    // Two-finger double-tap (smart zoom) = double-tap on the phone.
    override func smartMagnify(with e: NSEvent) {
        guard let s = session else { return }
        let p = phonePoint(e)
        s.touch(0, at: p); s.touch(1, at: p)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { s.touch(0, at: p); s.touch(1, at: p) }
    }

    override func keyDown(with e: NSEvent) {
        guard let s = session else { return }
        let cmd = e.modifierFlags.contains(.command)
        let chars = e.charactersIgnoringModifiers?.lowercased() ?? ""
        if cmd {
            switch chars {
            case "1": s.key(3)          // home
            case "2": s.key(187)        // recent apps
            case "3": s.allApps()
            case "4": s.notifications()
            case "5": s.quickSettings()
            case "v": if let t = NSPasteboard.general.string(forType: .string) { s.paste(t) }
            case "c": s.key(31, meta: 0x1000 | 0x2000)  // ctrl+c on the phone
            case "a": s.key(29, meta: 0x1000 | 0x2000)  // ctrl+a
            case "x": s.key(52, meta: 0x1000 | 0x2000)  // ctrl+x
            default: super.keyDown(with: e)
            }
            return
        }
        let special: [UInt16: Int32] = [36: 66, 76: 66, 51: 67, 117: 112, 48: 61, 53: 4,
                                        123: 21, 124: 22, 125: 20, 126: 19, 115: 122, 119: 123]
        if let k = special[e.keyCode] { s.key(k); return }
        if let t = e.characters, !t.isEmpty { s.text(t) }
    }
}

final class MirrorWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// Transparent area above the phone; holds the hover title bar and drags the window.
final class Chrome: NSView {
    var onHover: ((Bool) -> Void)?
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with e: NSEvent) { onHover?(true) }
    override func mouseExited(with e: NSEvent) { onHover?(false) }
}

final class DragArea: NSView {
    override func mouseDown(with e: NSEvent) { window?.performDrag(with: e) }
}

// MARK: - App

final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model = Model()
    var splash: NSWindow!
    var mirror: MirrorWindow?
    var screen: ScreenView?
    var session: Session?
    var signals: [DispatchSourceSignal] = []
    let started = Date()
    let barHeight: CGFloat = 40
    var wantMirror = true
    var pendingApp: String?
    let companion = Companion()
    var clipTimer: Timer?
    var useWatcher: Process?
    var watcherSerial: String?
    var inUseWait = false
    var lastClipCount = NSPasteboard.general.changeCount
    var lastPhoneClip = ""

    func applicationDidFinishLaunching(_ n: Notification) {
        let menu = NSMenu(), item = NSMenuItem(), sub = NSMenu()
        sub.addItem(withTitle: "Close Window", action: #selector(closeWindowAction), keyEquivalent: "w").target = self
        sub.addItem(withTitle: "Quit Paired", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.submenu = sub; menu.addItem(item)
        let phoneItem = NSMenuItem(), phoneMenu = NSMenu(title: "Phone")
        phoneMenu.addItem(withTitle: "Phone (Contacts & Keypad)…", action: #selector(goDialer), keyEquivalent: "k").target = self
        phoneMenu.addItem(.separator())
        for (title, key, sel) in [("Home", "1", #selector(goHome)), ("Recent Apps", "2", #selector(goRecents)),
                                  ("All Apps", "3", #selector(goApps)), ("Notifications", "4", #selector(goNotifications)),
                                  ("Quick Settings", "5", #selector(goQuickSettings))] {
            phoneMenu.addItem(withTitle: title, action: sel, keyEquivalent: key).target = self
        }
        phoneItem.submenu = phoneMenu; menu.addItem(phoneItem)
        NSApp.mainMenu = menu

        splash = MirrorWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 380), styleMask: .borderless, backing: .buffered, defer: false)
        splash.isOpaque = false
        splash.backgroundColor = .clear
        splash.hasShadow = true
        splash.isMovableByWindowBackground = true
        splash.contentView = NSHostingView(rootView: Splash(model: model))
        let vf = NSScreen.screens.first?.visibleFrame ?? .zero
        splash.setFrameOrigin(NSPoint(x: vf.midX - 150, y: vf.midY - 190))
        splash.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { NSApp.terminate(nil) }
            src.resume()
            signals.append(src)
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.keyCode == 53, self?.mirror?.isVisible != true { self?.closeMirror(); return nil }
            return e
        }
        companion.app = self
        companion.start()
        startClipboardSync()
        if CommandLine.arguments.contains("--background") {
            wantMirror = false
            splash.orderOut(nil)
            NSApp.setActivationPolicy(.accessory)
        } else {
            poll()
        }
    }

    // Opening the app (Dock, Spotlight, `phone`) while it runs in the menu bar.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        openMirror(); return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func openMirror(app package: String? = nil) {
        if let package { pendingApp = package }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if !wantMirror || session == nil {
            let connecting = wantMirror && session == nil && splash.isVisible
            wantMirror = true
            if session == nil {
                model.status = "Looking for your phone…"
                splash.alphaValue = 1
                splash.makeKeyAndOrderFront(nil)
                if !connecting { poll() }
                return
            }
        }
        mirror?.makeKeyAndOrderFront(nil)
        if let p = pendingApp { pendingApp = nil; session?.startApp(p) }
    }

    // The phone left Bluetooth range: close the window like iPhone Mirroring does.
    func phoneWentAway() {
        guard session != nil || splash.isVisible else { return }
        closeMirror()
    }

    func closeMirror() {
        wantMirror = false
        inUseWait = false
        stopUseWatcher()
        if let s = session {
            s.onEnd = nil
            s.displayPower(true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { s.stop() }
        }
        session = nil
        mirror?.orderOut(nil)
        splash.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
    }

    // Addresses the phone was last seen at (saved while it's plugged in).
    var addresses: [String] {
        get { UserDefaults.standard.stringArray(forKey: "addresses") ?? [] }
        // Newest first; only the last few, since each dead address costs a couple of seconds when reconnecting.
        set { UserDefaults.standard.set(((NSOrderedSet(array: newValue).array as? [String]) ?? []).prefix(4).map { $0 }, forKey: "addresses") }
    }

    @objc func closeWindowAction() { closeMirror() }
    @objc func goDialer() { companion.openDialer() }
    @objc func goHome() { session?.key(3) }
    @objc func goRecents() { session?.key(187) }
    @objc func goApps() { session?.allApps() }
    @objc func goNotifications() { session?.notifications() }
    @objc func goQuickSettings() { session?.quickSettings() }

    func poll() {
        DispatchQueue.global().async {
            let all = Session.adb(["devices", "-l"]).split(separator: "\n").map(String.init).dropFirst()
            func ready(_ l: String) -> Bool { l.split(separator: " ").dropFirst().first == "device" }
            let usb = all.first { $0.contains("usb:") && ready($0) }
            var serial = usb?.split(separator: " ").first.map(String.init)
            var wireless = false
            if let s = serial {
                // Plugged in: remember where to find the phone, and keep wireless access switched on.
                let ips = Session.adb(["-s", s, "shell", "ip -4 -o addr show | grep -E 'wlan|tun' | awk '{print $4}' | cut -d/ -f1"])
                    .split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                let tailscale = ips.filter { $0.hasPrefix("100.") }, lan = ips.filter { !$0.hasPrefix("100.") }
                DispatchQueue.main.async { self.addresses = tailscale + lan + self.addresses }
                if Session.adb(["-s", s, "shell", "getprop", "service.adb.tcp.port"]) != "5555" {
                    _ = Session.adb(["-s", s, "tcpip", "5555"])
                    sleep(3)
                }
            } else if let tcp = all.first(where: { !$0.contains("usb:") && ready($0) }) {
                serial = tcp.split(separator: " ").first.map(String.init); wireless = true
            } else {
                // Saved addresses first, then your own Tailscale phones (its Tailscale address can change).
                let known = DispatchQueue.main.sync(execute: { self.addresses })
                let found = Session.tailscalePhones().filter { !known.contains($0) }
                for ip in known + found {
                    if let s = Session.connectVerified(ip, known: known) {
                        serial = s; wireless = true
                        if found.contains(ip) { DispatchQueue.main.async { self.addresses = [ip] + self.addresses } }
                        break
                    }
                }
            }
            // Remember this phone's hardware serial, so a new address is only trusted if it's the same phone.
            if let s = serial {
                let id = Session.adb(["-s", s, "shell", "getprop", "ro.serialno"])
                if !id.isEmpty { UserDefaults.standard.set(id, forKey: "phoneSerial") }
            }
            let unauthorized = all.contains { $0.contains("unauthorized") }
            let name = serial.map { Session.adb(["-s", $0, "shell", "settings", "get", "global", "device_name"]) } ?? ""
            DispatchQueue.main.async {
                guard self.wantMirror else { return }
                if self.companion.requireBluetooth && !self.companion.nearby {
                    self.model.status = self.companion.btStatus.isEmpty ? "Checking Bluetooth…" : self.companion.btStatus
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if self.wantMirror && self.session == nil { self.poll() } }
                    return
                }
                guard let serial else {
                    self.model.status = unauthorized ? "Tap Allow on your phone"
                        : "Can't reach your phone.\nCheck Tailscale is on, or plug it in."
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.poll() }
                    return
                }
                if !name.isEmpty && name != "null" {
                    self.model.name = name
                    UserDefaults.standard.set(name, forKey: "name")
                }
                self.model.status = wireless ? "Connecting wirelessly…" : "Connecting…"
                self.connect(serial, wireless: wireless)
            }
        }
    }

    func connect(_ serial: String, wireless: Bool) {
        let s = Session(serial: serial, wireless: wireless)
        session = s
        s.onSize = { [weak self] size in self?.fit(size) }
        s.onFirstFrame = { [weak self] in
            guard let self else { return }
            let wait = max(0, 1.4 - Date().timeIntervalSince(self.started))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { self.reveal() }
        }
        s.onEnd = { [weak self] in self?.lost() }
        s.onClipboard = { [weak self] text in self?.phoneClipboard(text) }
        DispatchQueue.global().async {
            do { try s.start() } catch {
                DispatchQueue.main.async {
                    s.stop()
                    self.model.status = (error as NSError).localizedDescription
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        guard self.wantMirror else { return }
                        self.model.status = "Retrying…"; self.poll()
                    }
                }
            }
        }
    }

    func buildMirror() {
        let w = MirrorWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 900), styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = true
        w.delegate = self
        w.title = model.name
        w.collectionBehavior = [.fullScreenNone]

        let root = Chrome()
        let sv = ScreenView()
        let drag = DragArea()
        let bar = NSHostingView(rootView: TitleBar(model: model,
            close: { [weak self] in self?.closeMirror() },
            home: { [weak self] in self?.session?.key(3) },
            recents: { [weak self] in self?.session?.key(187) },
            apps: { [weak self] in self?.session?.allApps() },
            notifications: { [weak self] in self?.session?.notifications() }))
        root.addSubview(drag)
        root.addSubview(sv)
        root.addSubview(bar)
        for v in [drag, sv, bar] { v.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            drag.topAnchor.constraint(equalTo: root.topAnchor),
            drag.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            drag.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            drag.heightAnchor.constraint(equalToConstant: barHeight),
            sv.topAnchor.constraint(equalTo: root.topAnchor, constant: barHeight),
            sv.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sv.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            sv.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bar.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            bar.topAnchor.constraint(equalTo: root.topAnchor, constant: 4),
            bar.widthAnchor.constraint(equalTo: root.widthAnchor, multiplier: 0.86),
        ])
        root.onHover = { [weak self] on in self?.model.toolbar = on }
        sv.onDrop = { [weak self] urls in self?.companion.send(urls) }
        w.contentView = root
        mirror = w
        screen = sv
    }

    func fit(_ size: CGSize) {
        guard let w = mirror, size.width > 0, size.height > 0 else { return }
        let vf = (w.screen ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        var h = min(vf.height * 0.86, 920.0)
        var wd = h * size.width / size.height
        if wd > vf.width * 0.8 { wd = vf.width * 0.8; h = wd * size.height / size.width }
        let frame = w.frame
        let center = w.isVisible ? NSPoint(x: frame.midX, y: frame.midY) : NSPoint(x: vf.midX, y: vf.midY)
        let total = NSSize(width: wd, height: h + barHeight)
        w.contentAspectRatio = total
        w.setFrame(NSRect(x: center.x - total.width / 2, y: center.y - total.height / 2, width: total.width, height: total.height), display: true)
        w.invalidateShadow()
    }

    func reveal() {
        guard wantMirror, let s = session else { return }
        if mirror == nil { buildMirror() }
        guard let w = mirror, let sv = screen else { return }
        sv.attach(s)
        fit(s.size)
        s.displayPower(false)   // phone screen stays dark while you use it here
        w.alphaValue = 0
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(sv)
        NSApp.activate(ignoringOtherApps: true)
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.35
            splash.animator().alphaValue = 0
            w.animator().alphaValue = 1
        } completionHandler: {
            self.splash.orderOut(nil)
            self.splash.alphaValue = 1
            w.invalidateShadow()
        }
        if let p = pendingApp { pendingApp = nil; s.startApp(p) }
        startUseWatcher(s.serial)
    }

    // MARK: one place at a time, like iPhone Mirroring
    // Real touches, the power button or the fingerprint sensor on the phone mean you've picked it up:
    // hand it back to you and pause here until you lock it. (Taps from the Mac never show up here.)
    func startUseWatcher(_ serial: String) {
        stopUseWatcher()
        let script = """
        pkill -x getevent
        echo "DEVS $(getevent -pl 2>/dev/null | awk '/^add device/{d=$4} /name:/{ if (tolower($0) ~ /touch|pmic|power|fp_input|fingerprint/) print d }' | tr '\\n' ' ')"
        exec getevent -l
        """
        // getevent takes a single device, so watch them all and keep only the hand-operated ones.
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: ADB)
        p.arguments = ["-s", serial, "shell", script]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        let armed = Date().addingTimeInterval(1.5)
        var devs: Set<String> = [], pending = ""
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil; return }
            pending += String(decoding: data, as: UTF8.self)
            var lines = pending.components(separatedBy: "\n")
            pending = lines.removeLast()
            var hands = false
            for raw in lines {
                let l = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if l.hasPrefix("DEVS ") { devs = Set(l.dropFirst(5).split(separator: " ").map(String.init)); continue }
                guard Date() > armed, let colon = l.firstIndex(of: ":"), devs.contains(String(l[..<colon])) else { continue }
                if l.contains("ABS_MT_") || l.contains("BTN_TOUCH") || (l.contains("EV_KEY") && !l.contains("KEY_VOLUME")) { hands = true }
            }
            if hands { DispatchQueue.main.async { self?.phoneInUse() } }
        }
        p.terminationHandler = { p in clog("phone-use watcher ended (\(p.terminationStatus))") }
        try? p.run()
        useWatcher = p; watcherSerial = serial
        clog("phone-use watcher started")
    }

    func stopUseWatcher() {
        guard let p = useWatcher else { return }
        useWatcher = nil
        if p.isRunning { p.terminate() }
        // adb doesn't end the phone side when we hang up, so stop it there too.
        if let serial = watcherSerial {
            DispatchQueue.global().async { _ = Session.adb(["-s", serial, "shell", "pkill -x getevent"]) }
        }
    }

    func phoneInUse() {
        guard let s = session, !inUseWait else { return }
        stopUseWatcher()
        inUseWait = true
        clog("phone picked up: pausing mirroring")
        s.onEnd = nil
        s.displayPower(true)                     // light the phone's own screen
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            s.key(224)                           // WAKEUP, in case the power press put it to sleep
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { s.stop() }
        }
        session = nil
        mirror?.orderOut(nil)
        model.status = "\(model.name) is in use.\nLock your phone to continue here."
        splash.alphaValue = 1
        splash.makeKeyAndOrderFront(nil)
        waitForLock(s.serial)
    }

    // Resume once the phone is locked again (screen off).
    func waitForLock(_ serial: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            guard self.inUseWait, self.wantMirror else { self.inUseWait = false; return }
            DispatchQueue.global().async {
                let w = Session.adb(["-s", serial, "shell", "dumpsys power | grep -m1 mWakefulness="])
                DispatchQueue.main.async {
                    if w.contains("Asleep") || w.contains("Dozing") {
                        self.inUseWait = false
                        clog("phone locked: resuming mirroring")
                        self.model.status = "Connecting…"
                        self.poll()
                    } else {
                        self.waitForLock(serial)
                    }
                }
            }
        }
    }

    // Universal Clipboard. Phone -> Mac arrives from the server; Mac -> phone is checked twice a second.
    // Runs all the time over the background link, not only while the window is open.
    func phoneClipboard(_ text: String) {
        guard text != lastPhoneClip else { return }
        lastPhoneClip = text
        if NSPasteboard.general.string(forType: .string) == text { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        lastClipCount = NSPasteboard.general.changeCount
    }

    func startClipboardSync() {
        lastClipCount = NSPasteboard.general.changeCount
        clipTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let pb = NSPasteboard.general
            guard pb.changeCount != self.lastClipCount else { return }
            self.lastClipCount = pb.changeCount
            guard let t = pb.string(forType: .string), t != self.lastPhoneClip else { return }
            self.lastPhoneClip = t
            (self.companion.link ?? self.session)?.setClipboard(t, paste: false)
        }
    }

    // tel: and sms: links clicked anywhere on the Mac (Safari, Contacts, Mail…).
    func application(_ application: NSApplication, open urls: [URL]) {
        for u in urls {
            let target = u.absoluteString.split(separator: ":", maxSplits: 1).last.map(String.init)?.removingPercentEncoding ?? ""
            switch u.scheme?.lowercased() {
            case "tel", "telprompt": companion.call(target)
            case "sms", "imessage": companion.text(target)
            default: break
            }
        }
    }

    func lost() {
        stopUseWatcher()
        session = nil
        mirror?.orderOut(nil)
        guard wantMirror else { return }
        model.status = "Disconnected. Reconnecting…"
        splash.makeKeyAndOrderFront(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if self.wantMirror && self.session == nil { self.poll() } }
    }

    func windowDidResize(_ n: Notification) { mirror?.invalidateShadow() }

    func applicationWillTerminate(_ n: Notification) {
        session?.onEnd = nil
        session?.displayPower(true)
        usleep(150_000)
        session?.stop()
        useWatcher?.terminate()
        if let serial = watcherSerial { _ = Session.adb(["-s", serial, "shell", "pkill -x getevent"]) }
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
