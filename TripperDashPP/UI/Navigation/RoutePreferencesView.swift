//
//  RoutePreferencesView.swift
//  TripperDashPP
//
//  feat/route-waypoints — extracted from RoutePreviewSheet when the
//  under-map alternatives menu was retired in favour of in-map
//  picking. The preferences (avoid highways / tolls) are still reached
//  from the planning toolbar's sliders button.
//

import SwiftUI

struct RoutePreferencesView: View {
    @Environment(NavigationStore.self) private var store

    var body: some View {
        Form {
            Section("Preferências de rota") {
                Toggle("Evitar rodovias", isOn: Binding(
                    get: { store.settings.avoidHighways },
                    set: { store.setAvoidHighways($0) }
                ))
                Toggle("Evitar pedágios", isOn: Binding(
                    get: { store.settings.avoidTolls },
                    set: { store.setAvoidTolls($0) }
                ))
                Text("Alterar uma preferência recalcula todos os trechos da rota planejada.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Preferências")
        .navigationBarTitleDisplayMode(.inline)
    }
}
