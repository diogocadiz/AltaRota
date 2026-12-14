//
//  DestinationSearchSheet.swift
//  TripperDashPP
//
//  Phase 7b — full-screen sheet with sticky search field + live
//  autocomplete list. Selecting a row resolves it to a Destination
//  and calls `onPick`.
//

import MapKit
import SwiftUI

struct DestinationSearchSheet: View {
    @Environment(AppStatus.self) private var status
    @Environment(\.dismiss) private var dismiss

    /// Caller hook. Sheet auto-dismisses after invoking this.
    let onPick: (Destination) -> Void

    /// Optional text to seed the search field with on first appear — used
    /// by "Share to TripperDash++" when a shared link couldn't be geocoded
    /// but yielded a place/road label to look up manually.
    var initialQuery: String? = nil

    @State private var search = LocalSearchService()
    @State private var resolving: Bool = false
    @State private var resolveError: String?
    @State private var didSeed = false
    @State private var selectedCategory: LocalSearchService.QuickPOICategory?
    @State private var categoryResults: [LocalSearchService.NearbyPOIResult] = []
    @State private var loadingCategory = false

    var body: some View {
        NavigationStack {
            List {
                if let err = search.lastError ?? resolveError {
                    Section {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
                if search.query.isEmpty {
                    quickPOISection
                    if let cat = selectedCategory {
                        categoryResultsSection(cat)
                    } else {
                        let recents = status.recentDestinationsStore.items
                        if recents.isEmpty {
                            Section("Dica") {
                                Text("Digite um endereço, cole uma coordenada (-22.95, -43.21) ou link do Google Maps — ou toque nos atalhos acima.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Section {
                                ForEach(recents) { r in
                                    Button {
                                        onPick(r.destination)
                                        status.recentDestinationsStore.record(r.destination)
                                        dismiss()
                                    } label: {
                                        Label {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(r.name).foregroundStyle(.primary)
                                                if let line = r.addressLine, !line.isEmpty {
                                                    Text(line).font(.footnote).foregroundStyle(.secondary)
                                                }
                                            }
                                        } icon: {
                                            Image(systemName: "clock.arrow.circlepath")
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .contentShape(Rectangle())
                                    .swipeActions(edge: .trailing) {
                                        Button(role: .destructive) {
                                            status.recentDestinationsStore.remove(id: r.id)
                                        } label: {
                                            Label("Apagar", systemImage: "trash")
                                        }
                                    }
                                }
                            } header: {
                                HStack {
                                    Text("Recentes")
                                    Spacer()
                                    Button("Limpar") {
                                        status.recentDestinationsStore.clear()
                                    }
                                    .font(.footnote)
                                    .textCase(nil)
                                }
                            }
                        }
                    }
                } else {
                    pastedCoordinateOrLinkSection
                    if search.completions.isEmpty && search.osmOnly.isEmpty && !resolving
                        && !SharedDestinationResolver.looksLikeCoordinateOrMapLink(search.query) {
                        Section {
                            Text("Nenhum resultado ainda…")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                // Identify rows by offset + rendered content, not by the
                // element and not by offset alone. The completer
                // (MKLocalSearchCompleter) rewrites the whole array on every
                // keystroke and can emit content-duplicate rows; keying on the
                // element made SwiftUI's diff see a different item count than
                // it actually inserted into its backing UICollectionView,
                // crashing with "Invalid Number Of Items In Section".
                //
                // Bare offsets fixed the uniqueness half of that but are not
                // STABLE: when the array goes 5 → 3 items, offsets 0/1/2 now
                // address different places, so SwiftUI treats them as the same
                // rows with new content and animates a diff whose endpoints
                // disagree. A crash with this exact signature came back from
                // TestFlight on 1.0.2 (see `LocalSearchService.applyCompletions`
                // for the full report).
                //
                // `CompletionRow.id` therefore folds BOTH in: the offset keeps
                // content-duplicate rows distinct (the original bug), and the
                // title/subtitle make a changed place at the same offset read
                // as a genuinely different row (the new one). Dropping either
                // half reintroduces one of the two crashes.
                ForEach(CompletionRow.rows(from: search.completions)) { row in
                    let c = row.completion
                    Button {
                        Task { await pick(c) }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.title).foregroundStyle(.primary)
                            if !c.subtitle.isEmpty {
                                Text(c.subtitle).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    // .plain stops the List/Form from tinting the whole row
                    // label with the accent colour — otherwise the result
                    // titles render blue (accent) and are hard to read.
                    // Setting .foregroundStyle(.primary) on the Text alone
                    // does NOT override the button tint inside a List.
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
                    .disabled(resolving)
                }
                osmSection
            }
            .searchable(text: $search.query, prompt: "Endereço, coordenada ou link do Google Maps")
            .navigationTitle("Buscar destino")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") { dismiss() }
                }
            }
            .overlay {
                if resolving {
                    ProgressView("Localizando…")
                        .padding()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            // Cancels a pending Photon request once the sheet is gone.
            .onDisappear { search.query = "" }
            // The first fix can land after the sheet opened (cold launch):
            // bias to it then. Keyed on nil-ness, not the fix itself, so
            // later fixes don't reset the region and re-run the query.
            .onChange(of: status.locationService.lastFix == nil) {
                if search.biasCenter == nil { search.biasCenter = status.locationService.lastFix?.coordinate }
            }
            .task {
                // Seed the search bias from current GPS, if available.
                search.biasCenter = status.locationService.lastFix?.coordinate
                // "Share to TripperDash++" fallback: pre-fill the query with
                // the label recovered from an un-geocodable shared link so
                // the rider just picks from the results. Once only.
                if !didSeed, let seed = initialQuery,
                   !seed.trimmingCharacters(in: .whitespaces).isEmpty {
                    search.query = seed
                    didSeed = true
                }
            }
        }
    }

    @ViewBuilder private var quickPOISection: some View {
        Section("Paradas próximas") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(LocalSearchService.QuickPOICategory.allCases) { cat in
                        let isSelected = selectedCategory == cat
                        Button {
                            if isSelected {
                                selectedCategory = nil
                                categoryResults = []
                            } else {
                                Task { await loadCategory(cat) }
                            }
                        } label: {
                            Label(cat.label, systemImage: cat.iconSymbol)
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(
                                    isSelected ? categoryColor(cat) : categoryColor(cat).opacity(0.16),
                                    in: Capsule()
                                )
                                .foregroundStyle(isSelected ? .white : categoryColor(cat))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 4)
            }
            .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
        }
    }

    @ViewBuilder private func categoryResultsSection(_ cat: LocalSearchService.QuickPOICategory) -> some View {
        Section {
            if loadingCategory {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Buscando \(cat.label.lowercased()) próximos…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else if categoryResults.isEmpty {
                Text("Nenhum local encontrado por perto.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(categoryResults) { item in
                    Button {
                        status.recentDestinationsStore.record(item.destination)
                        onPick(item.destination)
                        dismiss()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: cat.iconSymbol)
                                .foregroundStyle(categoryColor(cat))
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.destination.name)
                                    .foregroundStyle(.primary)
                                if let line = item.destination.addressLine, !line.isEmpty {
                                    Text(line)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            Text(DashNavSettings.wireDistanceText(
                                meters: item.distanceMeters,
                                imperial: status.dashNavSettings.units == .imperial,
                                useCommaDecimal: status.dashNavSettings.useCommaDecimal
                            ))
                                .font(.caption.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
                }
            }
        } header: {
            HStack {
                Text("\(cat.label) próximos")
                Spacer()
                Button("Fechar") {
                    selectedCategory = nil
                    categoryResults = []
                }
                .font(.footnote)
                .textCase(nil)
            }
        }
    }

    private func categoryColor(_ cat: LocalSearchService.QuickPOICategory) -> Color {
        switch cat {
        case .fuel:       return .green
        case .restaurant: return .orange
        case .cafe:       return .brown
        case .repair:     return .blue
        }
    }

    private func loadCategory(_ cat: LocalSearchService.QuickPOICategory) async {
        selectedCategory = cat
        resolveError = nil
        guard let center = search.biasCenter ?? status.locationService.lastFix?.coordinate else {
            categoryResults = []
            resolveError = "Aguardando sinal de GPS para buscar locais próximos."
            return
        }
        loadingCategory = true
        defer { loadingCategory = false }
        do {
            categoryResults = try await LocalSearchService.searchNearby(cat, around: center)
        } catch {
            categoryResults = []
            resolveError = error.localizedDescription
        }
    }

    @ViewBuilder private var osmSection: some View {
        // Places Apple Maps doesn't know (#267). Photon hits carry
        // coordinates, so a tap picks directly, no resolve step.
        // Row ids fold offset + content, as for `CompletionRow`.
        let osm = search.osmOnly
        if !search.query.isEmpty && !osm.isEmpty {
            Section {
                ForEach(osm.enumerated().map { ("\($0.offset)\u{1F}\($0.element.name)\u{1F}\($0.element.addressLine ?? "")", $0.element) },
                        id: \.0) { _, d in
                    Button {
                        status.recentDestinationsStore.record(d)
                        onPick(d)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(d.name).foregroundStyle(.primary)
                            if let line = d.addressLine {
                                Text(line).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .contentShape(Rectangle())
                    .disabled(resolving)
                }
            } header: {
                Text("OpenStreetMap")
            } footer: {
                Text("© OpenStreetMap contributors")
            }
        }
    }

    @ViewBuilder private var pastedCoordinateOrLinkSection: some View {
        let q = search.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if SharedDestinationResolver.looksLikeCoordinateOrMapLink(q) {
            let syncCoord: CLLocationCoordinate2D? = {
                if let c = SharedDestinationResolver.parseLatLonPair(q) { return c }
                if case .waypoints(let wps) = SharedDestinationResolver.parse(url: SharedDestinationResolver.firstURL(in: q), text: q) {
                    return wps.last?.coordinate
                }
                return nil
            }()
            let syncName: String? = {
                if case .waypoints(let wps) = SharedDestinationResolver.parse(url: SharedDestinationResolver.firstURL(in: q), text: q) {
                    return wps.last?.name
                }
                return nil
            }()

            Section("Coordenada / Google Maps") {
                Button {
                    Task { await pickPastedCoordinateOrLink(q) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: syncCoord != nil ? "mappin.and.ellipse" : "link.circle.fill")
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            if let c = syncCoord {
                                Text(syncName ?? "Ir para coordenada exata")
                                    .foregroundStyle(.primary)
                                    .fontWeight(.semibold)
                                Text(String(format: "%.5f, %.5f", c.latitude, c.longitude))
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("Abrir link do Google Maps")
                                    .foregroundStyle(.primary)
                                    .fontWeight(.semibold)
                                Text("Toque para extrair a coordenada exata")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Image(systemName: "arrow.right.circle.fill")
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
                .disabled(resolving)
            }
        }
    }

    private func pickPastedCoordinateOrLink(_ rawText: String) async {
        resolving = true
        resolveError = nil
        defer { resolving = false }

        // 1) Direct decimal or DMS coordinate
        if let coord = SharedDestinationResolver.parseLatLonPair(rawText) {
            let addr = await search.reverseGeocode(coord)
            let fallbackName = String(format: "%.5f, %.5f", coord.latitude, coord.longitude)
            let dest = Destination(
                name: addr ?? fallbackName,
                addressLine: addr != nil ? fallbackName : "Coordenada do Google Maps",
                coordinate: coord
            )
            status.recentDestinationsStore.record(dest)
            onPick(dest)
            dismiss()
            return
        }

        // 2) Google Maps / Apple Maps / short-link (`maps.app.goo.gl`)
        let res = await SharedDestinationResolver.resolve(text: rawText, url: nil)
        switch res {
        case .waypoints(let wps):
            if let target = wps.last(where: { $0.coordinate != nil }), let coord = target.coordinate {
                let addr = await search.reverseGeocode(coord)
                let coordStr = String(format: "%.5f, %.5f", coord.latitude, coord.longitude)
                let dest = Destination(
                    name: target.name ?? addr ?? coordStr,
                    addressLine: addr ?? coordStr,
                    coordinate: coord
                )
                status.recentDestinationsStore.record(dest)
                onPick(dest)
                dismiss()
            } else if let name = wps.last?.name, !name.isEmpty {
                search.query = name
            } else {
                resolveError = "Não foi possível extrair a coordenada desse link."
            }
        case .searchHint(let hint):
            search.query = hint
        case .empty:
            resolveError = "Link ou coordenada não reconhecidos."
        }
    }

    private func pick(_ completion: MKLocalSearchCompletion) async {
        resolving = true
        resolveError = nil
        defer { resolving = false }
        do {
            let dest = try await search.resolve(completion)
            status.recentDestinationsStore.record(dest)
            onPick(dest)
            dismiss()
        } catch {
            resolveError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}

// MARK: - Stable row identity for completer results

/// One autocomplete row, carrying an identity that is BOTH unique within a
/// snapshot AND stable in content — the two properties SwiftUI's `List` diff
/// needs, and which neither `\.self` nor `\.offset` provides on its own.
///
/// `MKLocalSearchCompletion` is a reference type with no usable identity: two
/// results for the same place compare unequal, while genuinely different
/// results can render identically. Keying on the element itself once crashed
/// the app with "Invalid Number Of Items In Section"; keying on bare offsets
/// fixed that but let a changed place reuse a row identity, which is the
/// shape the 1.0.2 TestFlight crash came back in. Combining both closes each
/// other's gap — see the `ForEach` above and
/// `LocalSearchService.applyCompletions`.
private struct CompletionRow: Identifiable {
    let id: String
    let completion: MKLocalSearchCompletion

    static func rows(from completions: [MKLocalSearchCompletion]) -> [CompletionRow] {
        completions.enumerated().map { offset, c in
            CompletionRow(id: "\(offset)\u{1F}\(c.title)\u{1F}\(c.subtitle)", completion: c)
        }
    }
}
