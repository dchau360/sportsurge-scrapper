import SwiftUI

struct PopupSettingsView: View {
    @ObservedObject var popupManager: PopupManager
    @Environment(\.dismiss) private var dismiss

    private var sortedHosts: [String] {
        popupManager.domainPolicies.keys.sorted()
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Protection") {
                    Toggle("Ad & Popunder Network Blocker", isOn: $popupManager.contentBlockerEnabled)
                    HStack {
                        Text("Pop-ups Blocked This Session")
                        Spacer()
                        Text("\(popupManager.blockedCount)")
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Popup Domain Rules") {
                    if sortedHosts.isEmpty {
                        Text("No saved rules yet. When a pop-up tries to open, you can Allow, Deny, or Block that pop-up's domain.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(sortedHosts, id: \.self) { host in
                            HStack {
                                Text(host)
                                    .font(.subheadline)
                                    .lineLimit(1)
                                Spacer()
                                Picker("", selection: Binding(
                                    get: { popupManager.policy(for: host) },
                                    set: { popupManager.setPolicy($0, for: host) }
                                )) {
                                    ForEach(PopupPolicy.allCases) { policy in
                                        Text(policy.rawValue).tag(policy)
                                    }
                                }
                                .pickerStyle(.menu)
                                .labelsHidden()
                                .frame(width: 100)

                                Button(role: .destructive) {
                                    popupManager.removePolicy(for: host)
                                } label: {
                                    Image(systemName: "trash")
                                        .foregroundStyle(.red)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .onDelete { offsets in
                            for index in offsets {
                                popupManager.removePolicy(for: sortedHosts[index])
                            }
                        }

                        Button("Clear All Site Rules", role: .destructive) {
                            popupManager.clearAllPolicies()
                        }
                    }
                }
            }
            .navigationTitle("Pop-up Blocker")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }
}
