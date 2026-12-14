//
//  RootView.swift
//  TripperDashPP
//
//  Top-level navigation container: hosts MapPickerView in a
//  NavigationStack.
//

import SwiftUI

struct RootView: View {
    @Environment(AppStatus.self) private var status
    @Environment(\.colorScheme) private var colorScheme

    private var stitchTint: Color {
        colorScheme == .dark
            ? Color(red: 0.00, green: 0.941, blue: 1.000) // #00F0FF Stitch Dark Primary
            : Color(red: 0.00, green: 0.306, blue: 0.624) // #004E9F Stitch Light Primary
    }

    var body: some View {
        NavigationStack {
            MapPickerView()
                .navigationTitle("AltaRota")
                .navigationBarTitleDisplayMode(.inline)
        }
        .tint(stitchTint)
    }
}

#Preview {
    RootView()
        .environment(AppStatus())
}
