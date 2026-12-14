//
//  DestinationPreviewCard.swift
//  TripperDashPP
//
//  Compact, non-modal preview of a selected destination (June 2026
//  redesign). Replaces the old `DestinationPreviewSheet` modal.
//
//  Why an inline overlay instead of a `.sheet`:
//   - A modal sheet (even at `.medium`) covers ~half the map and, more
//     importantly, BLOCKS the map underneath — the rider couldn't tap a
//     nearby point to retarget without first dismissing the card.
//   - This card floats at the bottom over a still-live map. Long-pressing
//     another point on the map just re-seeds the card with the new
//     coordinate (handled by the parent's `onTap`), so "pick something,
//     then nudge to a neighbour" is one fluid gesture.
//
//  Layout: a single rounded card pinned to the bottom safe area. Title
//  + address on top, a tight action row below: "Add to favorites" (shown
//  as a non-tappable "Saved" label when the place is already a favorite)
//  and "Routes", which starts route planning. Deliberately short so the
//  map dominates.
//

import CoreLocation
import SwiftUI

struct DestinationPreviewCard: View {
    @Environment(NavigationStore.self) private var store
    @Environment(\.colorScheme) private var colorScheme

    let destination: Destination
    /// Begin route planning to this destination.
    let onCalculateRoutes: (Destination) -> Void
    /// Open the favorite editor seeded with this destination.
    let onAddToFavorites: (Destination) -> Void
    /// Dismiss the card (clears the selection in the parent).
    let onClose: () -> Void

    private var alreadyFavorited: Bool { store.isFavorited(destination) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header: icon + name/address + close.
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: alreadyFavorited
                      ? (store.matchingFavorite(for: destination)?.resolvedIconSymbol ?? "star.fill")
                      : "mappin.circle.fill")
                    .font(.title2)
                    .foregroundStyle(alreadyFavorited ? Color.accentColor : .red)
                    .frame(width: 28)

                VStack(alignment: .leading, spacing: 2) {
                    Text(destination.name)
                        .font(.headline)
                        .lineLimit(1)
                    if let addr = destination.addressLine, !addr.isEmpty {
                        Text(addr)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text(String(format: "%.5f, %.5f",
                                    destination.coordinate.latitude,
                                    destination.coordinate.longitude))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 0)

                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Fechar")
            }

            // Action row.
            HStack(spacing: 10) {
                if alreadyFavorited {
                    Label("Salvo", systemImage: "star.fill")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                } else {
                    Button {
                        onAddToFavorites(destination)
                    } label: {
                        Label("Favoritar", systemImage: "star")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    onCalculateRoutes(destination)
                } label: {
                    Label("Rotas", systemImage: "arrow.triangle.turn.up.right.diamond.fill")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color(red: 0.00, green: 0.467, blue: 0.784), in: RoundedRectangle(cornerRadius: 12))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .background(
            colorScheme == .dark
                ? Color(red: 0.078, green: 0.122, blue: 0.176).opacity(0.96)
                : Color.white.opacity(0.96),
            in: RoundedRectangle(cornerRadius: 18)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .strokeBorder(
                    colorScheme == .dark
                        ? Color(red: 0.00, green: 0.898, blue: 1.00).opacity(0.32)
                        : Color.black.opacity(0.10),
                    lineWidth: 1
                )
        )
        .shadow(color: .black.opacity(0.24), radius: 12, y: 4)
        .padding(.horizontal, 10)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}
