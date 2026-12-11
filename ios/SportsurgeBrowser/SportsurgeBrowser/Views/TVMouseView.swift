#if os(iOS)
import SwiftUI
import Network
import UIKit

// Phone-as-mouse for the Sportsurge Browser Android TV app.
// Speaks the same line protocol as android/.../RemoteMouseProtocol.kt over TCP port 47800,
// and finds TVs via Bonjour (_ssmouse._tcp).

final class TVMouseClient: ObservableObject {
    enum Status: Equatable {
        case idle
        case connecting(String)
        case needPin(String?)
        case connected(String)
        case failed(String)
    }

    struct FoundTV: Identifiable, Hashable {
        let id: String
        let endpoint: NWEndpoint
        var name: String { id }
    }

    static let port: UInt16 = 47800

    @Published var status: Status = .idle
    @Published var mode: String = ""
    @Published var tvs: [FoundTV] = []

    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var buffer = Data()
    private var hostKey = ""
    private var label = ""
    private let queue = DispatchQueue(label: "tvmouse")
    private let defaults = UserDefaults.standard

    var lastHost: String { defaults.string(forKey: "tvmouse.lastHost") ?? "" }

    private var clientId: String {
        if let id = defaults.string(forKey: "tvmouse.clientId") { return id }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        defaults.set(id, forKey: "tvmouse.clientId")
        return id
    }

    // MARK: Discovery

    func startBrowsing() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: "_ssmouse._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let list: [FoundTV] = results.compactMap {
                if case let .service(name, _, _, _) = $0.endpoint { return FoundTV(id: name, endpoint: $0.endpoint) }
                return nil
            }.sorted { $0.name < $1.name }
            DispatchQueue.main.async { self?.tvs = list }
        }
        b.start(queue: queue)
        browser = b
    }

    func stopBrowsing() {
        browser?.cancel()
        browser = nil
    }

    // MARK: Connection

    var lastTVName: String { defaults.string(forKey: "tvmouse.lastTV") ?? "" }

    func connect(to tv: FoundTV) {
        defaults.set(tv.name, forKey: "tvmouse.lastTV")
        connect(endpoint: tv.endpoint, key: tv.name, label: tv.name)
    }

    func connect(host raw: String) {
        let host = raw.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, let port = NWEndpoint.Port(rawValue: Self.port) else { return }
        defaults.set(host, forKey: "tvmouse.lastHost")
        connect(endpoint: .hostPort(host: NWEndpoint.Host(host), port: port), key: host, label: host)
    }

    private func connect(endpoint: NWEndpoint, key: String, label: String) {
        disconnect()
        hostKey = key
        self.label = label
        status = .connecting(label)
        mode = ""
        let params = NWParameters.tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
            tcp.connectionTimeout = 5
        }
        let c = NWConnection(to: endpoint, using: params)
        c.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c, c === self.connection else { return }
            switch state {
            case .ready:
                self.sendHello()
                self.receive(on: c)
            case .waiting(let error), .failed(let error):
                self.fail("Couldn't reach the TV (\(error.localizedDescription)).")
            default:
                break
            }
        }
        connection = c
        c.start(queue: queue)
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        buffer.removeAll()
        DispatchQueue.main.async { self.status = .idle }
    }

    private func fail(_ message: String) {
        connection?.cancel()
        connection = nil
        DispatchQueue.main.async { self.status = .failed(message) }
    }

    private func sendHello() {
        let token = defaults.string(forKey: "tvmouse.token.\(hostKey)") ?? "-"
        let name = UIDevice.current.name.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        send("HELLO \(clientId) \(token) \(name.isEmpty ? "iPhone" : name)")
    }

    private func receive(on c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self, c === self.connection else { return }
            if let data { self.buffer.append(data) }
            while let nl = self.buffer.firstIndex(of: 0x0A) {
                let lineData = self.buffer[self.buffer.startIndex..<nl]
                self.buffer.removeSubrange(self.buffer.startIndex...nl)
                if let line = String(data: lineData, encoding: .utf8) { self.handle(line.trimmingCharacters(in: .whitespaces)) }
            }
            if isComplete || error != nil {
                self.fail("The TV closed the connection.")
            } else {
                self.receive(on: c)
            }
        }
    }

    private func handle(_ line: String) {
        let parts = line.split(separator: " ").map(String.init)
        guard let cmd = parts.first else { return }
        DispatchQueue.main.async {
            switch cmd {
            case "OK":
                if parts.count > 1 { self.defaults.set(parts[1], forKey: "tvmouse.token.\(self.hostKey)") }
                self.status = .connected(self.label)
            case "PIN": self.status = .needPin(nil)
            case "BAD": self.status = .needPin("Wrong PIN, try again.")
            case "MODE": self.mode = parts.count > 1 ? parts[1] : ""
            default: break
            }
        }
    }

    // MARK: Commands

    func send(_ line: String) {
        guard let c = connection else { return }
        c.send(content: Data((line + "\n").utf8), completion: .contentProcessed { _ in })
    }

    /// Show "connecting" while the TV checks the PIN, instead of re-showing the PIN prompt.
    func awaitPinReply() { status = .connecting(label) }

    /// Send to TV: open the page in the TV's Sportsurge browser.
    func openURL(_ url: String) { send("OPEN " + Data(url.utf8).base64EncodedString()) }

    func submitPin(_ pin: String) { send("PIN \(pin.trimmingCharacters(in: .whitespaces))") }
    func move(_ dx: CGFloat, _ dy: CGFloat) { send(String(format: "M %.1f %.1f", dx, dy)) }
    func scroll(_ dx: CGFloat, _ dy: CGFloat) { send(String(format: "S %.1f %.1f", dx, dy)) }
    func type(_ text: String) {
        guard !text.isEmpty else { return }
        send("T " + Data(text.utf8).base64EncodedString())
    }
}

// MARK: - Touchpad surface

/// One finger drags the cursor, tap clicks, long-press long-clicks,
/// two fingers scroll, two-finger tap goes Back.
final class TouchpadSurface: UIView {
    var client: TVMouseClient?

    private var last = CGPoint.zero
    private var lastTime: TimeInterval = 0
    private var down = CGPoint.zero
    private var downTime: TimeInterval = 0
    private var maxTouches = 0
    private var moved = false
    private var longPressed = false
    private var scrolling = false
    private var longPressTimer: Timer?
    private let slop: CGFloat = 8
    private let tapFeedback = UIImpactFeedbackGenerator(style: .light)
    private let longFeedback = UIImpactFeedbackGenerator(style: .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
    }

    required init?(coder: NSCoder) { fatalError() }

    private func activeTouches(_ event: UIEvent?) -> [UITouch] {
        (event?.touches(for: self) ?? []).filter { $0.phase != .ended && $0.phase != .cancelled }
    }

    private func centroid(_ touches: [UITouch]) -> CGPoint {
        guard !touches.isEmpty else { return last }
        let sum = touches.reduce(CGPoint.zero) { acc, t in
            let p = t.location(in: self)
            return CGPoint(x: acc.x + p.x, y: acc.y + p.y)
        }
        return CGPoint(x: sum.x / CGFloat(touches.count), y: sum.y / CGFloat(touches.count))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let active = activeTouches(event)
        if active.count == touches.count {
            // First finger(s) down: start a new gesture.
            down = centroid(active)
            downTime = event?.timestamp ?? 0
            lastTime = downTime
            maxTouches = active.count
            moved = false
            longPressed = false
            scrolling = active.count >= 2
            tapFeedback.prepare()
            if !scrolling { scheduleLongPress() }
        } else {
            maxTouches = max(maxTouches, active.count)
            if active.count >= 2 { scrolling = true; cancelLongPress() }
        }
        last = centroid(active)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        let active = activeTouches(event)
        let p = centroid(active)
        let now = event?.timestamp ?? 0
        let dx = p.x - last.x
        let dy = p.y - last.y
        if !moved && hypot(p.x - down.x, p.y - down.y) > slop {
            moved = true
            cancelLongPress()
        }
        if moved {
            if scrolling && active.count >= 2 {
                client?.scroll(dx * 4, dy * 4)
            } else if !scrolling && !longPressed {
                let dt = max(0.001, now - lastTime) * 1000 // ms
                let speed = hypot(dx, dy) / CGFloat(dt)     // points per ms
                let gain = 3 * (1 + min(speed, 2) * 1.5)
                client?.move(dx * gain, dy * gain)
            }
        }
        last = p
        lastTime = now
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        let remaining = activeTouches(event)
        if remaining.isEmpty {
            cancelLongPress()
            let quick = (event?.timestamp ?? 0) - downTime < 0.3
            if !moved && !longPressed && quick {
                client?.send(maxTouches >= 2 ? "BACK" : "C")
                tapFeedback.impactOccurred()
            }
        } else {
            last = centroid(remaining) // re-anchor so the cursor doesn't jump
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        cancelLongPress()
    }

    private func scheduleLongPress() {
        cancelLongPress()
        longPressTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
            guard let self, !self.moved, self.maxTouches == 1 else { return }
            self.longPressed = true
            self.client?.send("LC")
            self.longFeedback.impactOccurred()
        }
    }

    private func cancelLongPress() {
        longPressTimer?.invalidate()
        longPressTimer = nil
    }
}

struct TouchpadRepresentable: UIViewRepresentable {
    let client: TVMouseClient
    func makeUIView(context: Context) -> TouchpadSurface {
        let v = TouchpadSurface()
        v.client = client
        v.backgroundColor = .clear
        return v
    }
    func updateUIView(_ uiView: TouchpadSurface, context: Context) { uiView.client = client }
}

// MARK: - Hold-to-scroll button

/// Scrolls the TV while pressed (a quick tap scrolls a little), stops on release.
struct HoldToScrollButton: View {
    let title: String
    let systemImage: String
    let client: TVMouseClient
    let up: Bool

    @State private var timer: Timer?
    @State private var pressed = false

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: systemImage).font(.title2)
            Text(title).font(.caption).multilineTextAlignment(.center)
        }
        .foregroundStyle(Color.accentColor)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.accentColor.opacity(pressed ? 0.3 : 0.12))
        )
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in start() }
                .onEnded { _ in stop() }
        )
        .onDisappear { stop() }
        .accessibilityAddTraits(.isButton)
    }

    private func start() {
        guard timer == nil else { return }
        pressed = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        // Scrolling up = finger drags down (+y) on the TV; scrolling down = finger drags up (-y).
        let dy: CGFloat = up ? 28 : -28
        client.scroll(0, dy)
        timer = Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { _ in client.scroll(0, dy) }
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        pressed = false
    }
}

// MARK: - Screen

struct TVMouseView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var client = TVMouseClient()
    @State private var manualHost = ""
    @State private var pin = ""
    @State private var typed = ""
    @State private var suppressTyping = false

    private var isConnected: Bool {
        if case .connected = client.status { return true }
        return false
    }

    var body: some View {
        NavigationStack {
            Group {
                if case let .connected(name) = client.status {
                    padView(name: name)
                } else {
                    pickerView
                }
            }
            .navigationTitle("TV Mouse")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { client.disconnect(); dismiss() }
                }
                if isConnected {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Disconnect") { client.disconnect() }
                    }
                }
            }
        }
        .onAppear {
            manualHost = client.lastHost
            client.startBrowsing()
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            client.stopBrowsing()
            client.disconnect()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .alert("Pair with TV", isPresented: Binding(
            get: { if case .needPin = client.status { return true }; return false },
            // Closing the alert (e.g. after tapping Pair) just waits for the TV's answer;
            // only the Cancel button disconnects.
            set: { if !$0, case .needPin = client.status { client.awaitPinReply() } }
        )) {
            TextField("4-digit PIN", text: $pin).keyboardType(.numberPad)
            Button("Pair") { client.submitPin(pin); pin = "" }
            Button("Cancel", role: .cancel) { client.disconnect() }
        } message: {
            if case let .needPin(err) = client.status, let err {
                Text("\(err)\nEnter the PIN shown at the top of the TV screen.")
            } else {
                Text("Enter the PIN shown at the top of the TV screen.")
            }
        }
    }

    private var pickerView: some View {
        List {
            Section {
                Text("Use this phone as a mouse for the Sportsurge Browser app on your Android TV. The TV must be on the same Wi-Fi and have Phone Mouse turned on (hold the 🖱 button in the TV app to check).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if case let .failed(message) = client.status {
                Section { Text(message).foregroundStyle(.red).font(.footnote) }
            }
            if case let .connecting(name) = client.status {
                Section { HStack { ProgressView(); Text("Connecting to \(name)…") } }
            }
            Section("TVs on this network") {
                if client.tvs.isEmpty {
                    HStack { ProgressView(); Text("Searching…").foregroundStyle(.secondary) }
                }
                ForEach(client.tvs) { tv in
                    Button { client.connect(to: tv) } label: {
                        Label(tv.name, systemImage: "tv")
                    }
                }
            }
            Section("Or enter the TV's IP address") {
                HStack {
                    TextField("e.g. 10.0.0.26", text: $manualHost)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { client.connect(host: manualHost) }
                    Button("Connect") { client.connect(host: manualHost) }
                        .disabled(manualHost.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func padView(name: String) -> some View {
        VStack(spacing: 12) {
            HStack {
                Circle().fill(client.mode == "limited" ? Color.orange : Color.green).frame(width: 8, height: 8)
                Text(client.mode == "limited"
                     ? "Connected to \(name) (limited: accept \"Allow debugging\" on the TV for full taps & scrolling)"
                     : "Connected to \(name)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
            }

            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16)
                        .fill(Color(.secondarySystemBackground))
                    Text("Drag to move\nTap to click · Long-press to long-click\nTwo-finger drag to scroll · Two-finger tap = Back")
                        .multilineTextAlignment(.center)
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                        .allowsHitTesting(false)
                    TouchpadRepresentable(client: client)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                }

                // Scroll Up / Scroll Down down the right side of the touchpad: hold to keep scrolling.
                VStack(spacing: 8) {
                    HoldToScrollButton(title: "Scroll Up", systemImage: "chevron.up", client: client, up: true)
                    HoldToScrollButton(title: "Scroll Down", systemImage: "chevron.down", client: client, up: false)
                }
                .frame(width: 72)
            }

            TextField("⌨  Type here to send text to the TV", text: $typed)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .onChange(of: typed) { old, new in sendTextDiff(old: old, new: new) }
                .onSubmit {
                    client.send("ENTER")
                    suppressTyping = true
                    typed = ""
                }

            HStack(spacing: 10) {
                keyButton("Back", systemImage: "chevron.backward", command: "BACK")
                keyButton("Home", systemImage: "house", command: "HOME")
                keyButton("Refresh", systemImage: "arrow.clockwise", command: "REFRESH")
                keyButton("Apps", systemImage: "square.on.square", command: "RECENTS")
            }
        }
        .padding()
    }

    /// Mirror edits to the TV: delete what changed at the end, then type the new tail.
    private func sendTextDiff(old: String, new: String) {
        if suppressTyping { suppressTyping = false; return }
        let common = zip(old, new).prefix { $0 == $1 }.count
        for _ in 0..<(old.count - common) { client.send("BKSP") }
        client.type(String(new.dropFirst(common)))
    }

    private func keyButton(_ title: String, systemImage: String, command: String) -> some View {
        Button {
            client.send(command)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } label: {
            VStack(spacing: 4) {
                Image(systemName: systemImage)
                Text(title).font(.caption)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
    }
}
#endif
