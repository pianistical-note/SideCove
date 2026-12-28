//
//  JITView.swift
//  SideCove
//
//  Created by Berton Yang on 12/24/26.
//

import SwiftUI

struct JITView: View {
    private enum JITScriptMode: String, CaseIterable, Identifiable {
        case universalTXM = "universal.js (TXM)"
        case legacyPreTXM = "legacy.js (Pre-TXM)"

        var id: String { rawValue }
    }

    @Environment(TunnelVPNMonitor.self) private var tunnelVPNMonitor
    @Environment(RPPairingStore.self) private var pairingStore
    @State private var selectedScript: JITScriptMode = .universalTXM

    var body: some View {
        NavigationStack {
            List {
                
                Section {
                    ContentUnavailableView {
                        Label("No JIT-Eligible Apps", systemImage: "bolt.fill")
                    } description: {
                        Text("Sideloaded apps signed with get-task-allow will appear here for one-tap JIT activation.")
                    }
                    .listRowBackground(Color.clear)
                } header: {
                    Text("Target Apps")
                }
                
                Section {
                    NavigationLink {
                        TunnelVPNSettingsView()
                    } label: {
                        LabeledContent("Loopback VPN") {
                            TunnelVPNStatusBadge(status: tunnelVPNMonitor.status)
                        }
                    }
                    NavigationLink {
                        RPPairingSettingsView()
                    } label: {
                        LabeledContent("RPPairing Tunnel") {
                            RPPairingStatusBadge(status: pairingStore.badgeStatus)
                        }
                    }
                    LabeledContent("Developer Disk Image", value: "Not Mounted")
                } header: {
                    Text("Connection")
                } footer: {
                    Text("Uses StikJIT and SideCove's shared RPPairing credentials to mount the personalized DDI and attach debugserver.")
                }

                Section {
                    Picker("Activation Script", selection: $selectedScript) {
                        ForEach(JITScriptMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                } header: {
                    Text("TXM Configuration")
                }

                
            }
            .navigationTitle("JIT")
        }
    }
}

#Preview {
    JITView()
        .environment(TunnelVPNMonitor(autoStart: false, inMemory: true))
        .environment(RPPairingStore(inMemory: true))
}
