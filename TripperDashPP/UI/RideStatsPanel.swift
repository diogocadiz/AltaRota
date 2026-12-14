//
//  RideStatsPanel.swift
//  TripperDashPP
//
//  On-phone ride summary card. Reads the observable RideStatsService and
//  renders the ride totals through RideStatsFormatting, honouring the
//  rider's metric/imperial unit choice. Phone-side only — none of this is
//  sent to the dash.
//
//  Shown back on the picker AFTER a ride (gated on `stats.startedAt` in
//  MapPickerView), holding the frozen totals until the session ends (the
//  bike link goes fully down → RideStatsService.reset()) or a new route
//  resumes folding. There is no enable toggle, but the rider can dismiss
//  this instance via the close button — it covers a lot of the map on
//  smaller phones, so MapPickerView tracks the dismissal as transient
//  `@State` and clears it the moment the next leg starts folding
//  (`RideStatsService.state == .running`), so the summary is back for
//  the next arrival instead of staying hidden for the rest of the ride.
//  Closing also drops the persisted copy (`acknowledgeSummary()`), so a
//  closed summary doesn't come back on the next app launch.
//

import SwiftUI

struct RideStatsPanel: View {
    @Environment(AppStatus.self) private var status
    @Environment(\.colorScheme) private var colorScheme

    /// Dismiss this panel instance. MapPickerView owns the actual
    /// hidden/shown `@State` — this view just reports the tap.
    let onClose: () -> Void

    /// Tracks the post-ride "Save ride" action: nil = not yet saved,
    /// non-nil = the id of the SavedRoute we created (so the button flips
    /// to a "Saved to routes" confirmation and won't double-save the same
    /// ride).
    @State private var savedRouteId: UUID?

    private var stats: RideStats { status.rideStats.stats }
    private var imperial: Bool { status.dashNavSettings.units == .imperial }
    private var useCommaDecimal: Bool { status.dashNavSettings.decimalSeparator == .comma }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Viagem", systemImage: "gauge.with.needle")
                    .font(.headline)
                Spacer()
                if status.rideStats.state == .paused {
                    Text("PAUSADO")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Ocultar resumo da viagem")
            }

            // Hero: distance ridden.
            Text(RideStatsFormatting.distance(stats.distanceMeters, imperial: imperial, useCommaDecimal: useCommaDecimal))
                .font(.system(size: 40, weight: .bold, design: .rounded))
                .foregroundStyle(colorScheme == .dark ? Color(red: 0.00, green: 0.898, blue: 1.00) : Color(red: 0.00, green: 0.467, blue: 0.784))
                .monospacedDigit()
                .contentTransition(.numericText())

            // Two-column grid of the supporting figures.
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 10) {
                GridRow {
                    stat("Em mov.", RideStatsFormatting.duration(stats.movingSeconds))
                    stat("Total", RideStatsFormatting.duration(stats.elapsedSeconds))
                }
                GridRow {
                    stat("Média", RideStatsFormatting.speed(stats.averageSpeedMps, imperial: imperial))
                    stat("Máx.", RideStatsFormatting.speed(stats.maxSpeedMps, imperial: imperial))
                }
                GridRow {
                    stat("Subida", "≈ " + RideStatsFormatting.elevation(stats.elevationGainMeters, imperial: imperial))
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                }
            }

            // Save the recorded ride into the Saved routes library. Only
            // shown when the trip computer captured a track
            // (`hasRecordedTrack`) — an empty ride has nothing to save.
            // Saving builds a `.track` SavedRoute (same shape as a GPX
            // import), so the ride then lives in Saved routes where it can
            // be navigated again or exported to a GPX file. Once saved the
            // button flips to a confirmation and disables, so a ride can't
            // be double-added.
            if status.rideStats.hasRecordedTrack {
                Button {
                    guard savedRouteId == nil,
                          let route = status.rideStats.makeSavedRoute() else { return }
                    status.savedRoutesStore.add(route)
                    savedRouteId = route.id
                } label: {
                    Label(savedRouteId == nil ? "Salvar viagem" : "Salvo em rotas",
                          systemImage: savedRouteId == nil ? "bookmark" : "checkmark.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background((savedRouteId == nil ? Color.accentColor : Color.green).opacity(0.15))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(savedRouteId != nil)
                .accessibilityLabel(savedRouteId == nil
                                    ? "Salvar esta viagem nas suas rotas"
                                    : "Viagem salva nas suas rotas")
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            colorScheme == .dark
                ? Color(red: 0.078, green: 0.122, blue: 0.176).opacity(0.96)
                : Color.white.opacity(0.96)
        )
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .strokeBorder(
                    colorScheme == .dark
                        ? Color(red: 0.133, green: 0.200, blue: 0.282)
                        : Color.black.opacity(0.08),
                    lineWidth: 1
                )
        )
    }

    /// A small labelled figure: caption on top, value below.
    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label.uppercased())
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.weight(.semibold))
                .monospacedDigit()
        }
    }
}
