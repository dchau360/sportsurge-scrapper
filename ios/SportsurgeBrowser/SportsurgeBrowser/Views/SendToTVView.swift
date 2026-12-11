#if os(iOS)
import SwiftUI

/// "Send to TV": an editable address (pre-filled with the current page) opened in the
/// Sportsurge browser on an Android TV, over the phone-mouse connection.
struct SendToTVView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var client = TVMouseClient()
    @State private var url: String
    @State private var selectedTV: String = ""
    @State private var manualHost: String = ""
    @State private var pin = ""
    @State private var sent = false

    init(initialURL: String) {
        _url = State(initialValue: initialURL)
    }

    private var isBusy: Bool {
        switch client.status {
        case .connecting, .needPin: return true
        default: return false
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Address") {
                    TextField("https://…", text: $url, axis: .vertical)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .lineLimit(1...4)
                }

                Section("TV") {
                    if client.tvs.isEmpty {
                        HStack { ProgressView(); Text("Searching for TVs…").foregroundStyle(.secondary) }
                    }
                    ForEach(client.tvs) { tv in
                        Button {
                            selectedTV = tv.name
                            manualHost = ""
                        } label: {
                            HStack {
                                Label(tv.name, systemImage: "tv")
                                Spacer()
                                if selectedTV == tv.name { Image(systemName: "checkmark") }
                            }
                        }
                    }
                    TextField("or the TV's IP address, e.g. 10.0.0.26", text: $manualHost)
                        .keyboardType(.numbersAndPunctuation)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onChange(of: manualHost) { _, new in if !new.isEmpty { selectedTV = "" } }
                }

                if case let .failed(message) = client.status {
                    Section { Text(message).foregroundStyle(.red).font(.footnote) }
                }
                if case let .connecting(name) = client.status {
                    Section { HStack { ProgressView(); Text("Sending to \(name)…") } }
                }
            }
            .navigationTitle("Send to TV")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { client.disconnect(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") { send() }
                        .disabled(url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || (selectedTV.isEmpty && manualHost.trimmingCharacters(in: .whitespaces).isEmpty)
                                  || isBusy)
                }
            }
        }
        .onAppear {
            client.startBrowsing()
            selectedTV = client.lastTVName
            if selectedTV.isEmpty { manualHost = client.lastHost }
        }
        .onDisappear {
            client.stopBrowsing()
            client.disconnect()
        }
        .onChange(of: client.tvs) { _, tvs in
            // Pick the only TV automatically if nothing is chosen yet.
            if selectedTV.isEmpty && manualHost.isEmpty, tvs.count == 1 { selectedTV = tvs[0].name }
        }
        .onChange(of: client.status) { _, status in
            guard case .connected = status, !sent else { return }
            sent = true
            client.openURL(url.trimmingCharacters(in: .whitespacesAndNewlines))
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            // Let the message go out before closing the connection.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                client.disconnect()
                dismiss()
            }
        }
        .alert("Pair with TV", isPresented: Binding(
            get: { if case .needPin = client.status { return true }; return false },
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

    private func send() {
        sent = false
        if let tv = client.tvs.first(where: { $0.name == selectedTV }) {
            client.connect(to: tv)
        } else {
            client.connect(host: manualHost)
        }
    }
}
#endif
