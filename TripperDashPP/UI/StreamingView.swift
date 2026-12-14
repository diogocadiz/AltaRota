//
//  StreamingView.swift
//  TripperDashPP
//
//  Settings surface. The actual stream lifecycle is driven from
//  MapPickerView: starting navigation (or a free ride) also starts the RTP
//  pipeline (MapViewSource → H264Encoder → RtpPacketizer), and ending it
//  tears it down. This view is settings only — manage bikes, pick units /
//  voice / alerts / map style, clear caches, read the build.
//

import CoreLocation
import OSLog
import StoreKit
import SwiftUI
import UniformTypeIdentifiers

/// Stitch Design System Light (`#F8F9FF`) & Dark (`#0D131B`) Cockpit form surface.
private struct StitchCockpitFormModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    func body(content: Content) -> some View {
        content
            .scrollContentBackground(.hidden)
            .background(
                colorScheme == .dark
                    ? Color(red: 0.051, green: 0.075, blue: 0.106) // #0D131B Stitch Dark
                    : Color(red: 0.973, green: 0.976, blue: 1.000) // #F8F9FF Stitch Light
            )
    }
}

private extension View {
    func stitchCockpitForm() -> some View {
        modifier(StitchCockpitFormModifier())
    }
}

struct StreamingView: View {
    @Environment(AppStatus.self) private var status
    @Environment(\.dismiss) private var dismiss

    /// Presents the "add bike" form sheet.
    @State private var showAddBike = false

    /// The bike whose name the edit sheet is changing (swipe → Edit).
    @State private var editingBike: SavedBike?

    /// Debug and TestFlight builds only, see `LogExportSection.isAvailable`.
    @State private var canExportLog = false

    /// Allow connecting/editing the garage only when we're not actively
    /// connected or mid-handshake. Idle and error states are both safe
    /// entry points for (re)connecting.
    private var isEditableState: Bool {
        switch status.bikeLink.state {
        case .idle, .error: return true
        case .connecting, .handshaking, .reconnecting, .connected: return false
        }
    }

    /// One bike in the garage list: the rider's name on top, its Wi-Fi SSID
    /// as a monospaced subtitle, a Connect button on the trail. Connect is
    /// disabled while demo mode is on (nothing to connect to) or the link
    /// is busy.
    @ViewBuilder
    private func bikeRow(_ bike: SavedBike) -> some View {
        HStack {
            Image(systemName: "bicycle")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(bike.displayName)
                Text(bike.ssid)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Conectar") {
                status.connect(to: bike)
                dismiss()
            }
            .buttonStyle(.borderless)
            .disabled(status.bikeLink.demoMode || !isEditableState)
        }
    }

    /// The "add a bike" row: a button that opens a short form sheet where the
    /// rider names the bike and enters its Wi-Fi SSID.
    @ViewBuilder
    private var addBikeRow: some View {
        Button {
            showAddBike = true
        } label: {
            Label("Adicionar moto", systemImage: "plus.circle.fill")
        }
    }

    /// A category row with a color-coded Moto-HUD squircle icon badge.
    private func categoryRow(_ title: String, icon: String, tint: Color = Color(red: 0.00, green: 0.467, blue: 0.784), value: String) -> some View {
        LabeledContent {
            Text(value)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        } label: {
            HStack(spacing: 11) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(tint, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                Text(title)
            }
        }
    }

    var body: some View {
        Form {
            Section {
                if status.savedBikes.bikes.isEmpty {
                    Text("Nenhuma moto cadastrada. Adicione a rede Wi-Fi do seu Tripper abaixo (RE_XXXX_XXXXXX).")
                        .foregroundStyle(.secondary)
                        .font(.footnote)
                } else {
                    ForEach(status.savedBikes.bikes) { bike in
                        bikeRow(bike)
                            .swipeActions {
                                // Deleting drops the iOS Wi-Fi config too —
                                // not while the link is using it. Renaming
                                // is a label only, so it's always offered.
                                if isEditableState {
                                    Button("Remover", role: .destructive) {
                                        status.removeBike(id: bike.id)
                                    }
                                }
                                Button("Editar") { editingBike = bike }
                                    .tint(.blue)
                            }
                    }
                }
                addBikeRow

                Toggle("Modo demonstração", isOn: Binding(
                    get: { status.bikeLink.demoMode },
                    set: { status.bikeLink.demoMode = $0 }
                ))
                .disabled(!isEditableState)
            } header: {
                Text("Motos")
            } footer: {
                Text("O modo demonstração simula o painel na tela sem a moto — ideal para testar o app sem o hardware. GPS, rotas e voz continuam reais; nada é enviado por Wi-Fi.")
            }

            // Everything else lives one level down, one page per category, so
            // each page has room for its own explanations.
            Section {
                NavigationLink {
                    MapSettings()
                } label: {
                    categoryRow("Mapa", icon: "map.fill",
                                tint: Color(red: 0.00, green: 0.467, blue: 0.784),
                                value: status.mapStyleSettings.tileProvider.shortLabel
                                    + " · " + status.mapStyleSettings.theme.label)
                }
                NavigationLink {
                    DashDisplaySettings()
                } label: {
                    categoryRow("Tela do painel", icon: "speedometer",
                                tint: Color(red: 0.00, green: 0.66, blue: 0.90),
                                value: status.dashNavSettings.alertBannerStyle == .curved ? "Curva" : "Reta")
                }
                NavigationLink {
                    NavigationSettings()
                } label: {
                    categoryRow("Navegação e alertas", icon: "arrow.triangle.turn.up.right.diamond.fill",
                                tint: Color(red: 0.96, green: 0.62, blue: 0.04),
                                value: status.dashNavSettings.voiceEnabled
                                    ? status.dashNavSettings.voiceLanguage.label : "Voz desligada")
                }
                NavigationLink {
                    RiskAlertsSettings()
                } label: {
                    categoryRow("Alertas de risco (RJ)", icon: "exclamationmark.shield.fill",
                                tint: Color(red: 1.00, green: 0.20, blue: 0.29),
                                value: status.dashNavSettings.riskAlertsEnabled
                                    ? "\(status.riskZoneStore.zones.count) áreas"
                                    : "Desligado")
                }
                NavigationLink {
                    SpotifySettings()
                } label: {
                    categoryRow("Spotify (Joystick)", icon: "music.note",
                                tint: Color(red: 0.114, green: 0.725, blue: 0.329),
                                value: status.dashMediaControl.spotify.isConnected
                                    ? "Conectado" : "Desconectado")
                }
            }

            // Debug and TestFlight builds only, never the App Store: the log
            // carries destination and street names and Wi-Fi network names.
            // On the root page so testers find it first time.
            if canExportLog {
                LogExportSection()
            }

            Section {
                NavigationLink {
                    AboutSettings()
                } label: {
                    categoryRow("Sobre", icon: "info.circle", value: status.buildVersion)
                }
            }

            Section {
                NavigationLink {
                    SupportView()
                } label: {
                    Label {
                        Text("Apoiar o projeto")
                    } icon: {
                        Image(systemName: "heart.fill").foregroundStyle(.red)
                    }
                }
            }
        }
        .stitchCockpitForm()
        .navigationTitle("Configurações")
        .task { canExportLog = await LogExportSection.isAvailable() }
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showAddBike) {
            AddBikeSheet { name, ssid in
                status.addBike(name: name, ssid: ssid)
            }
        }
        .sheet(item: $editingBike) { bike in
            AddBikeSheet(editing: bike) { name, _ in
                status.savedBikes.rename(id: bike.id, to: name)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("Fechar") { dismiss() }
            }
        }
    }
}

/// Settings → Map.
private struct MapSettings: View {
    @Environment(AppStatus.self) private var status
    @State private var tomtomKey = LiveTrafficConfig.apiKey
    @State private var testingTraffic = false
    @State private var trafficFeedback: String?
    @State private var trafficFeedbackError = false
    @State private var googleMapsKey = MapTileProviderConfig.googleAPIKey
    @State private var testingGoogle = false
    @State private var googleFeedback: String?
    @State private var googleFeedbackError = false
    @State private var customXYZInput = MapTileProviderConfig.customURLTemplate
    @State private var customXYZFeedback: String?
    @State private var customXYZError = false
    @State private var customHazardFeedback: String?
    @State private var customHazardFeedbackError = false

    var body: some View {
        Form {
            Section {
                Picker("Provedor de mapa", selection: Binding(
                    get: { status.mapStyleSettings.tileProvider },
                    set: { status.setMapTileProvider($0) }
                )) {
                    ForEach(MapTileProvider.allCases) { p in
                        Text(p.label).tag(p)
                    }
                }

                if status.mapStyleSettings.tileProvider.requiresGoogleAPIKey {
                    TextField("Chave Google Map Tiles API", text: $googleMapsKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())

                    Button {
                        Task {
                            testingGoogle = true
                            googleFeedback = nil
                            MapTileProviderConfig.saveGoogleAPIKey(googleMapsKey)
                            let res = await GoogleMapTilesSessionManager.shared.testKey(
                                googleMapsKey,
                                provider: status.mapStyleSettings.tileProvider
                            )
                            testingGoogle = false
                            googleFeedback = res.message
                            googleFeedbackError = !res.ok
                            if res.ok {
                                status.mapViewSource.restyleCurrentRoute()
                            }
                        }
                    } label: {
                        HStack {
                            Label("Salvar e testar Google Maps", systemImage: "checkmark.circle")
                            if testingGoogle {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(testingGoogle || googleMapsKey.trimmingCharacters(in: .whitespaces).isEmpty)

                    if let msg = googleFeedback {
                        Text(msg)
                            .font(.footnote)
                            .foregroundStyle(googleFeedbackError ? .red : .green)
                    }

                    Link("Ativar Google Map Tiles API (100 mil blocos grátis/mês)",
                         destination: URL(string: "https://console.cloud.google.com/apis/library/tile.googleapis.com")!)
                        .font(.footnote)
                }

                if status.mapStyleSettings.tileProvider == .customXYZ {
                    TextField("https://tile.openstreetmap.org/{z}/{x}/{y}.png", text: $customXYZInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.footnote.monospaced())

                    Button {
                        let trimmed = customXYZInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        if MapTileProviderConfig.isValidCustomTemplate(trimmed) {
                            status.setCustomTileURLTemplate(trimmed)
                            customXYZFeedback = "URL XYZ salva! Os novos blocos já estão ativos."
                            customXYZError = false
                        } else {
                            customXYZFeedback = "URL inválida: use https://... contendo {z}, {x} e {y}."
                            customXYZError = true
                        }
                    } label: {
                        Label("Salvar URL personalizada", systemImage: "checkmark.circle")
                    }
                    .disabled(customXYZInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if let msg = customXYZFeedback {
                        Text(msg)
                            .font(.footnote)
                            .foregroundStyle(customXYZError ? .red : .green)
                    }
                }

                Toggle(isOn: Binding(
                    get: { status.mapStyleSettings.preloadRouteMapEnabled },
                    set: { status.setPreloadRouteMapEnabled($0) }
                )) {
                    Label("Baixar mapa ao traçar rota", systemImage: "arrow.down.circle.fill")
                }
            } header: {
                Text("Fonte do mapa e modo offline")
            } footer: {
                if status.mapStyleSettings.tileProvider.requiresGoogleAPIKey {
                    Text("O Google Maps oficial usa a 2D Map Tiles API (100 mil blocos grátis/mês no Google Cloud). Sem chave salva, o app usa OpenStreetMap automaticamente. Para cache offline de 30 dias ao traçar a rota, use OpenStreetMap ou Esri.")
                } else if status.mapStyleSettings.tileProvider == .customXYZ {
                    Text("Cole qualquer servidor de mapa XYZ (ex.: CyclOSM ou servidor próprio) com os marcadores {z}, {x} e {y} (e opcionalmente {s}). Sem URL válida, o app volta para o OpenStreetMap padrão.")
                } else {
                    Text("Todos os estilos gratuitos (OpenStreetMap, Esri Ruas, Esri Noturno, Esri Minimalista, OSM Clean e Esri Satélite) funcionam sem chave de API e baixam automaticamente para o cache offline de 30 dias ao traçar a rota.")
                }
            }

            Section {
                Button {
                    status.setMapTileProvider(.esriCleanUrban)
                    status.setMapTheme(.apple)
                    status.setMapStyleMode(.auto)
                } label: {
                    Label("Ativar Estilo Apple (Claro e Escuro automático)", systemImage: "map.fill")
                }
                Picker("Tema visual", selection: Binding(
                    get: { status.mapStyleSettings.theme },
                    set: { status.setMapTheme($0) }
                )) {
                    ForEach(MapVisualTheme.allCases) { t in
                        Text(t.label).tag(t)
                    }
                }
                Picker("Aparência", selection: Binding(
                    get: { status.mapStyleSettings.mode },
                    set: { status.setMapStyleMode($0) }
                )) {
                    ForEach(MapStyleSettings.Mode.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }
                if status.mapStyleSettings.mode == .auto {
                    LabeledContent("Agora",
                                   value: status.effectiveMapStyle == .dark ? "Escuro" : "Claro")
                }
                Picker("Perspectiva do mapa", selection: Binding<Int>(
                    get: {
                        guard status.mapStyleSettings.perspective else { return 0 }
                        return status.mapStyleSettings.tiltDegrees <= 46 ? 1 : 2
                    },
                    set: { mode in
                        switch mode {
                        case 0:
                            status.setMapPerspective(false)
                        case 1:
                            status.setMapPerspective(true)
                            status.setMapTiltDegrees(42)
                        default:
                            status.setMapPerspective(true)
                            status.setMapTiltDegrees(55)
                        }
                    }
                )) {
                    Text("2D (Plano)").tag(0)
                    Text("2.5D (Bird's-Eye)").tag(1)
                    Text("3D Panorâmico").tag(2)
                }
                if status.mapStyleSettings.perspective {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Inclinação 2.5D / 3D")
                            Spacer()
                            Text("\(Int(status.mapStyleSettings.tiltDegrees.rounded()))°")
                                .font(.body.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: { status.mapStyleSettings.tiltDegrees },
                                set: { status.setMapTiltDegrees($0) }
                            ),
                            in: DashPerspective.minAdjustableTilt...DashPerspective.maxTilt,
                            step: 1
                        )
                    }
                    .padding(.vertical, 2)
                }
                Picker("Barra inferior", selection: Binding(
                    get: { status.dashNavSettings.bottomRow },
                    set: { status.setBottomRow($0) }
                )) {
                    ForEach(DashNavSettings.BottomRow.allCases) { row in
                        Text(row.label).tag(row)
                    }
                }
                Text("O Estilo Apple usa paleta grafite/clara inspirada no Apple Maps com rota azul iOS (ideal com Esri Urbano Limpo). O Estilo Waze usa azul-ardósia com rota roxa neon. Automático alterna Claro/Escuro pelo sol no GPS.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Link("Dados do mapa © colaboradores do OpenStreetMap",
                     destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                    .font(.caption)
            }

            Section {
                Toggle(isOn: Binding(
                    get: { status.mapStyleSettings.liveTrafficEnabled },
                    set: { status.setLiveTrafficEnabled($0) }
                )) {
                    Label("Mapa de trânsito ao vivo", systemImage: "car.2.fill")
                }

                if status.mapStyleSettings.liveTrafficEnabled {
                    TextField("Chave API TomTom (grátis para o painel)", text: $tomtomKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())

                    Button {
                        Task {
                            testingTraffic = true
                            trafficFeedback = nil
                            LiveTrafficConfig.saveAPIKey(tomtomKey)
                            let res = await LiveTrafficTileFetcher.shared.testKey(tomtomKey)
                            testingTraffic = false
                            trafficFeedback = res.message
                            trafficFeedbackError = !res.ok
                            if res.ok {
                                status.refreshLiveTrafficTiles()
                            }
                        }
                    } label: {
                        HStack {
                            Label("Salvar e testar trânsito no painel", systemImage: "checkmark.circle")
                            if testingTraffic {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(testingTraffic || tomtomKey.trimmingCharacters(in: .whitespaces).isEmpty)

                    if let msg = trafficFeedback {
                        Text(msg)
                            .font(.footnote)
                            .foregroundStyle(trafficFeedbackError ? .red : .green)
                    }

                    LabeledContent("Incidentes ao vivo (TomTom)") {
                        Text(status.liveTomTomIncidents.isEmpty
                             ? (status.lastTomTomIncidentsSync == nil ? "Aguardando GPS" : "Nenhum na área")
                             : "\(status.liveTomTomIncidents.count) na área")
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        Task { await status.refreshTomTomIncidentsNow() }
                    } label: {
                        Label("Atualizar acidentes, obras e alagamentos", systemImage: "arrow.clockwise.circle")
                    }
                    .disabled(tomtomKey.trimmingCharacters(in: .whitespaces).isEmpty)

                    Link("Criar chave gratuita TomTom (2.500 req/dia)",
                         destination: URL(string: "https://developer.tomtom.com")!)
                        .font(.footnote)
                }
            } header: {
                Text("Trânsito e incidentes ao vivo")
            } footer: {
                Text("A mesma chave gratuita da TomTom desenha o trânsito em tempo real nas ruas do painel E acende automaticamente os novos ícones 3D de Acidente, Obras, Inundação e Pista escorregadia (atualiza a cada 2 min).")
            }

            Section {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    ForEach(CustomHazardKind.allCases) { kind in
                        Button {
                            let ok = status.addCustomHazard(kind)
                            customHazardFeedback = ok
                                ? "Marcado: \(kind.label) na sua posição atual!"
                                : "Aguardando sinal de GPS para marcar o ponto."
                            customHazardFeedbackError = !ok
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: kind.sfSymbol)
                                Text(kind.shortLabel)
                                    .lineLimit(1)
                            }
                            .font(.footnote.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.vertical, 4)

                if let msg = customHazardFeedback {
                    Text(msg)
                        .font(.footnote)
                        .foregroundStyle(customHazardFeedbackError ? .orange : .green)
                }

                if !status.customHazardStore.isEmpty {
                    LabeledContent("Meus alertas salvos", value: "\(status.customHazardStore.count)")
                    ForEach(status.customHazardStore.items.prefix(5)) { item in
                        HStack {
                            Image(systemName: item.kind.sfSymbol)
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.kind.label)
                                    .font(.subheadline)
                                Text(String(format: "%.4f, %.4f", item.lat, item.lon))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                status.removeCustomHazard(id: item.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                    Button(role: .destructive) {
                        status.clearCustomHazards()
                        customHazardFeedback = nil
                    } label: {
                        Label("Limpar todos os meus alertas", systemImage: "trash")
                    }
                }
            } header: {
                Text("Marcar alerta na via (estilo Waze)")
            } footer: {
                Text("Toque em qualquer alerta para salvar um pin Apple 3D na sua posição GPS atual (Buraco, Alagamento, Ladrão/Área de risco, Acidente, Obras, Inundação ou Pista escorregadia). Fica salvo offline no iPhone para todas as próximas viagens.")
            }

            Section {
                Toggle(isOn: Binding(
                    get: { status.dashNavSettings.poiFuelEnabled },
                    set: { status.dashNavSettings.poiFuelEnabled = $0 }
                )) {
                    Label("Postos de gasolina", systemImage: "fuelpump.fill")
                }
                Toggle(isOn: Binding(
                    get: { status.dashNavSettings.poiRestaurantEnabled },
                    set: { status.dashNavSettings.poiRestaurantEnabled = $0 }
                )) {
                    Label("Restaurantes", systemImage: "fork.knife")
                }
                Toggle(isOn: Binding(
                    get: { status.dashNavSettings.poiCafeEnabled },
                    set: { status.dashNavSettings.poiCafeEnabled = $0 }
                )) {
                    Label("Cafés", systemImage: "cup.and.saucer.fill")
                }
            } header: {
                Text("Pontos no mapa")
            } footer: {
                Text("Exibe marcadores de postos, restaurantes e cafés no mapa do painel ao longo da rota ou ao seu redor no Free Ride.")
            }

            MapCacheSection()
        }
        .stitchCockpitForm()
        .navigationTitle("Mapa")
    }
}

/// Settings → Dash display: what the dash shows besides the map.
private struct DashDisplaySettings: View {
    @Environment(AppStatus.self) private var status

    var body: some View {
        Form {
            Section {
                Picker("Qualidade do vídeo", selection: Binding(
                    get: { status.dashNavSettings.videoQuality },
                    set: { status.dashNavSettings.videoQuality = $0 }
                )) {
                    ForEach(DashNavSettings.VideoQuality.allCases) { q in
                        Text(q.label).tag(q)
                    }
                }
            } header: {
                Text("Transmissão para o painel")
            } footer: {
                Text("Alta nitidez (800 kbps) reduz o embaçamento nas curvas mantendo o Wi-Fi estável. Use Ultra (1.000 kbps) para máxima nitidez ou Estável (512 kbps) se notar travamentos. A mudança vale na próxima projeção.")
            }

            Section {
                Picker("Unidades", selection: Binding(
                    get: { status.dashNavSettings.units },
                    set: { status.dashNavSettings.units = $0 }
                )) {
                    ForEach(DashNavSettings.UnitSystem.allCases) { u in
                        Text(u.label).tag(u)
                    }
                }
                Picker("Separador decimal", selection: Binding(
                    get: { status.dashNavSettings.decimalSeparator },
                    set: { status.dashNavSettings.decimalSeparator = $0 }
                )) {
                    ForEach(DashNavSettings.DecimalSeparator.allCases) { d in
                        Text(d.label).tag(d)
                    }
                }
                Picker("Relógio", selection: Binding(
                    get: { status.dashNavSettings.clockFormat },
                    set: { status.dashNavSettings.clockFormat = $0 }
                )) {
                    ForEach(DashNavSettings.ClockFormat.allCases) { c in
                        Text(c.label).tag(c)
                    }
                }
            }

            Section {
                Picker("Estilo da faixa de alerta", selection: Binding(
                    get: { status.dashNavSettings.alertBannerStyle },
                    set: { status.setAlertBannerStyle($0) }
                )) {
                    ForEach(DashNavSettings.AlertBannerStyle.allCases) { style in
                        Text(style.label).tag(style)
                    }
                }
                Toggle(isOn: Binding(
                    get: { status.dashNavSettings.topTurnModalEnabled },
                    set: { status.dashNavSettings.topTurnModalEnabled = $0 }
                )) {
                    Label("Modal de curva no topo", systemImage: "rectangle.topthird.inset.filled")
                }
                Toggle(isOn: Binding(
                    get: { status.dashNavSettings.showCurrentStreetBar },
                    set: { status.dashNavSettings.showCurrentStreetBar = $0 }
                )) {
                    Label("Barra inferior fixa (Rua • ETA • Status)", systemImage: "signpost.right.fill")
                }
            } header: {
                Text("Faixas e layout AltaRota")
            } footer: {
                Text("Escolha entre Faixa Curva (acompanhando o aro redondo do painel) ou Faixa Reta (trapézio invertido). Radares e câmeras mudam dinamicamente entre Verde, Amarelo e Vermelho conforme sua velocidade.")
            }

            Section {
                Toggle(isOn: Binding(
                    get: { status.dashNavSettings.callStateEnabled },
                    set: { status.dashNavSettings.callStateEnabled = $0 }
                )) {
                    Text("Chamadas recebidas")
                }

                Toggle(isOn: Binding(
                    get: { status.dashNavSettings.whatsappNotificationsEnabled },
                    set: { status.dashNavSettings.whatsappNotificationsEnabled = $0 }
                )) {
                    Label("Notificações do WhatsApp", systemImage: "message.fill")
                }

                if status.dashNavSettings.whatsappNotificationsEnabled {
                    Button {
                        status.triggerWhatsAppNotification(
                            sender: "Grupo Motoclube",
                            text: "Chegando no posto da serra em 10 min!"
                        )
                    } label: {
                        Label("Testar notificação WhatsApp no painel", systemImage: "paperplane.fill")
                    }
                }

                if status.dashNavSettings.callStateEnabled {
                    Button {
                        status.triggerCallNotification(
                            source: "LIGAÇÃO WHATSAPP",
                            caller: "Mariana Santos",
                            subtitle: "Celular"
                        )
                    } label: {
                        Label("Testar modal de ligação no painel", systemImage: "phone.arrow.down.left.fill")
                    }
                }

                Toggle(isOn: Binding(
                    get: { status.dashNavSettings.weatherAlertsEnabled },
                    set: { status.dashNavSettings.weatherAlertsEnabled = $0 }
                )) {
                    Text("Alertas de clima")
                }
            } header: {
                Text("Notificações")
            } footer: {
                Text("Por segurança do iOS, apps terceiros não podem ler notificações do WhatsApp direto. Para receber no painel: 1) Ative \"Compartilhar Notificações do Sistema\" no Bluetooth da moto (ANCS nativo), ou 2) Use uma automação do app Atalhos chamando tripperdash://notify?app=whatsapp&sender=Nome&text=Mensagem.")
            }
        }
        .stitchCockpitForm()
        .navigationTitle("Tela do painel")
    }
}

/// Settings → Navigation: voice, ride alerts along the road, live traffic.
private struct NavigationSettings: View {
    @Environment(AppStatus.self) private var status

    @State private var showMapaRadarImporter = false
    @State private var mapaRadarMessage: String?
    @State private var mapaRadarIsError = false

    private static var supportedMapaRadarTypes: [UTType] {
        var types: [UTType] = [.plainText, .commaSeparatedText, .xml, .data]
        if let gpx = UTType(filenameExtension: "gpx") { types.insert(gpx, at: 0) }
        if let kml = UTType(filenameExtension: "kml") { types.insert(kml, at: 0) }
        if let txt = UTType(filenameExtension: "txt") { types.insert(txt, at: 0) }
        return types
    }

    var body: some View {
        Form {
            Section("Voz") {
                Toggle(isOn: Binding(
                    get: { status.dashNavSettings.voiceEnabled },
                    set: {
                        status.dashNavSettings.voiceEnabled = $0
                        // Keep the synth's cheap gate in lock-step so a
                        // just-toggled-off setting silences the next prompt
                        // immediately, and toggling off mid-ride stops any
                        // sentence in flight.
                        status.voiceNavigator.enabled = $0
                        if !$0 { status.voiceNavigator.stop() }
                    }
                )) {
                    Text("Navegação por voz")
                }

                if status.dashNavSettings.voiceEnabled {
                    Picker("Idioma", selection: Binding(
                        get: { status.dashNavSettings.voiceLanguage },
                        set: { status.dashNavSettings.voiceLanguage = $0 }
                    )) {
                        ForEach(VoiceLanguage.allCases) { l in
                            Text(l.label).tag(l)
                        }
                    }
                    // Waze's "less chatty": drop the ~1 km prompt.
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.voiceFewerPrompts },
                        set: { status.dashNavSettings.voiceFewerPrompts = $0 }
                    )) {
                        Text("Menos avisos de voz")
                    }
                }
            }

            Section {
                Toggle(isOn: Binding(
                    get: { status.dashNavSettings.speedCamerasEnabled },
                    set: { status.dashNavSettings.speedCamerasEnabled = $0 }
                )) {
                    Text("Radares de velocidade")
                }
                // Each spoken alert sits under the alert it speaks, and only
                // shows when there is a voice and something to speak about.
                if status.dashNavSettings.speedCamerasEnabled {
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.radarModeEnabled },
                        set: { status.dashNavSettings.radarModeEnabled = $0 }
                    )) {
                        Label("Alerta Meia-Lua estilo Radarbot", systemImage: "dot.radiowaves.left.and.right")
                    }
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.radarBeepEnabled },
                        set: { status.dashNavSettings.radarBeepEnabled = $0 }
                    )) {
                        Label("Bipes progressivos de radar", systemImage: "speaker.wave.2")
                    }
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.voiceSpeedCameraEnabled },
                        set: { status.dashNavSettings.voiceSpeedCameraEnabled = $0 }
                    )) {
                        Label("Aviso de voz do radar", systemImage: "waveform")
                    }
                    Picker("Voz de alertas", selection: Binding(
                        get: { status.dashNavSettings.alertVoicePack },
                        set: { newPack in
                            status.dashNavSettings.alertVoicePack = newPack
                            status.voiceNavigator.startSession()
                            if let clips = VoiceNavigator.radarClipAssets(
                                pack: newPack, kind: .fixed, limitDisplay: 60
                            ) {
                                _ = status.voiceNavigator.playClipSequence(clips, priority: .critical)
                            } else {
                                _ = status.voiceNavigator.speak(
                                    VoicePhrase.speedCamera(.portuguese, kind: .fixed, limit: 60),
                                    language: VoiceLanguage.portuguese.rawValue,
                                    priority: .critical,
                                    bypassGlobalDisable: true
                                )
                            }
                        }
                    )) {
                        ForEach(DashNavSettings.AlertVoicePack.allCases) { pack in
                            Text(pack.label).tag(pack)
                        }
                    }
                }
                Toggle(isOn: Binding(
                    get: { status.dashNavSettings.roadHazardsEnabled },
                    set: { status.dashNavSettings.roadHazardsEnabled = $0 }
                )) {
                    Text("Perigos na via")
                }
                if status.dashNavSettings.roadHazardsEnabled {
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.hazardBumpsEnabled },
                        set: { status.dashNavSettings.hazardBumpsEnabled = $0 }
                    )) {
                        Label("Lombadas", systemImage: "chevron.compact.up")
                    }
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.hazardCrossingsEnabled },
                        set: { status.dashNavSettings.hazardCrossingsEnabled = $0 }
                    )) {
                        Label("Passagens de nível", systemImage: "xmark")
                    }
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.hazardFordsEnabled },
                        set: { status.dashNavSettings.hazardFordsEnabled = $0 }
                    )) {
                        Label("Passagens molhadas", systemImage: "water.waves")
                    }
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.hazardWarningsEnabled },
                        set: { status.dashNavSettings.hazardWarningsEnabled = $0 }
                    )) {
                        Label("Placas de perigo", systemImage: "exclamationmark.triangle")
                    }
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.hazardTollsEnabled },
                        set: { status.dashNavSettings.hazardTollsEnabled = $0 }
                    )) {
                        Label("Pedágios, Polícia Rodoviária e fronteiras", systemImage: "flag")
                    }
                }
                if status.dashNavSettings.voiceEnabled && status.dashNavSettings.roadHazardsEnabled {
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.voiceRoadHazardsEnabled },
                        set: { status.dashNavSettings.voiceRoadHazardsEnabled = $0 }
                    )) {
                        Text("Avisar perigos por voz")
                    }
                }

                Picker("Limite de velocidade", selection: Binding(
                    get: { status.dashNavSettings.speedLimitDisplay },
                    set: { status.dashNavSettings.speedLimitDisplay = $0 }
                )) {
                    ForEach(DashNavSettings.SpeedLimitDisplay.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                if status.dashNavSettings.voiceEnabled && status.dashNavSettings.speedLimitDisplay != .off {
                    Toggle(isOn: Binding(
                        get: { status.dashNavSettings.voiceSpeedLimitEnabled },
                        set: { status.dashNavSettings.voiceSpeedLimitEnabled = $0 }
                    )) {
                        Text("Avisar limite de velocidade por voz")
                    }
                }
                // The spoken warning uses the same tolerance in every sign mode.
                if status.dashNavSettings.speedLimitDisplay == .overOnly
                    || (status.dashNavSettings.voiceEnabled
                        && status.dashNavSettings.voiceSpeedLimitEnabled
                        && status.dashNavSettings.speedLimitDisplay != .off) {
                    Stepper(
                        "Tolerância: +\(status.dashNavSettings.speedLimitOverToleranceDisplay) \(status.dashNavSettings.speedLimitToleranceUnit)",
                        value: Binding(
                            get: { status.dashNavSettings.speedLimitOverToleranceDisplay },
                            set: { status.dashNavSettings.speedLimitOverToleranceDisplay = $0 }
                        ),
                        in: 0...20
                    )
                }
            } header: {
                Text("Alertas")
            } footer: {
                Text("Radares, câmeras, lombadas, pedágios e PRF usam a base oficial do MapaRadar quando importada abaixo (100% offline, com prioridade), combinada com OpenStreetMap.")
            }

            Section {
                if status.mapaRadarStore.isEmpty {
                    LabeledContent("Status", value: "Não importada (usando OSM)")
                } else {
                    LabeledContent("Radares carregados", value: "\(status.mapaRadarStore.cameraCount)")
                    LabeledContent("PRF / Pedágios / Lombadas", value: "\(status.mapaRadarStore.hazardCount)")
                    if let file = status.mapaRadarStore.sourceFileName {
                        LabeledContent("Arquivo", value: file)
                    }
                }
                Button {
                    showMapaRadarImporter = true
                } label: {
                    Label("Importar base do MapaRadar (.txt / .gpx / .kml)",
                          systemImage: "square.and.arrow.down")
                }
                Link(destination: URL(string: "https://maparadar.com")!) {
                    Label("Baixar lista oficial em maparadar.com", systemImage: "safari")
                }
                if !status.mapaRadarStore.isEmpty {
                    Button(role: .destructive) {
                        status.mapaRadarStore.clear()
                        status.refreshMapaRadarOverlays()
                        mapaRadarMessage = "Base MapaRadar removida."
                        mapaRadarIsError = false
                    } label: {
                        Label("Limpar base MapaRadar", systemImage: "trash")
                    }
                }
                if let msg = mapaRadarMessage {
                    Text(msg)
                        .font(.footnote)
                        .foregroundStyle(mapaRadarIsError ? .red : .green)
                }
            } header: {
                Text("Base oficial MapaRadar (Brasil)")
            } footer: {
                Text("No site maparadar.com → Exportar, baixe no formato iGO / iGO Primo (speedcam.txt), GPX ou KML e importe aqui. Todos os 7 tipos (Radar Fixo, Móvel, Semáforo c/ Câmera, Semáforo c/ Radar, PRF, Pedágio e Lombada) funcionam 100% offline sem duplicar pontos do OSM.")
            }

            Section {
                Toggle(isOn: Binding(
                    get: { status.dashNavSettings.trafficRerouteEnabled },
                    set: { status.dashNavSettings.trafficRerouteEnabled = $0 }
                )) {
                    Text("Desviar de trânsito automaticamente")
                }
                if status.dashNavSettings.trafficRerouteEnabled {
                    Stepper(
                        "Só se economizar ≥ \(status.dashNavSettings.trafficRerouteSavingMinutes) min",
                        value: Binding(
                            get: { status.dashNavSettings.trafficRerouteSavingMinutes },
                            set: { status.dashNavSettings.trafficRerouteSavingMinutes = $0 }
                        ),
                        in: 1...30
                    )
                }
            } header: {
                Text("Trânsito ao vivo")
            } footer: {
                Text("Durante a navegação, verifica o trânsito no Apple Maps e alterna automaticamente para uma rota mais rápida.")
            }

            // Route preferences (avoid highways / tolls) are deliberately not
            // here: they live only behind the planning toolbar's sliders
            // button, so there's a single place to edit them.
        }
        .stitchCockpitForm()
        .navigationTitle("Navegação e alertas")
        .fileImporter(isPresented: $showMapaRadarImporter,
                      allowedContentTypes: Self.supportedMapaRadarTypes) { result in
            switch result {
            case .success(let url):
                do {
                    let counts = try status.mapaRadarStore.importFile(at: url)
                    status.refreshMapaRadarOverlays()
                    mapaRadarMessage = "Importados \(counts.cameras) radares e \(counts.hazards) pontos de \(url.lastPathComponent)."
                    mapaRadarIsError = false
                } catch {
                    mapaRadarMessage = error.localizedDescription
                    mapaRadarIsError = true
                }
            case .failure(let err):
                mapaRadarMessage = err.localizedDescription
                mapaRadarIsError = true
            }
        }
    }
}

/// Settings → Alertas de risco (RJ).
private struct RiskAlertsSettings: View {
    @Environment(AppStatus.self) private var status

    @State private var showImporter = false
    @State private var importMessage: String?
    @State private var importIsError = false

    @State private var fcEmail = ""
    @State private var fcPassword = ""
    @State private var testingFC = false
    @State private var fcStatus: String?
    @State private var fcIsError = false

    private static var supportedRiskTypes: [UTType] {
        var types: [UTType] = [.json, .xml, .data]
        if let gj = UTType(filenameExtension: "geojson") { types.insert(gj, at: 0) }
        if let kml = UTType(filenameExtension: "kml") { types.insert(kml, at: 0) }
        return types
    }

    var body: some View {
        Form {
            Section {
                Toggle("Ativar alertas de risco", isOn: Binding(
                    get: { status.dashNavSettings.riskAlertsEnabled },
                    set: {
                        status.dashNavSettings.riskAlertsEnabled = $0
                        status.syncRiskLayerToMapAndLoop()
                    }
                ))
                if status.dashNavSettings.riskAlertsEnabled {
                    Toggle("Aviso de voz (pt-BR)", isOn: Binding(
                        get: { status.dashNavSettings.riskVoiceAlertsEnabled },
                        set: { status.dashNavSettings.riskVoiceAlertsEnabled = $0 }
                    ))
                    Stepper(
                        "Raio de alerta: \(Int(status.dashNavSettings.riskAlertRadiusMeters)) m",
                        value: Binding(
                            get: { status.dashNavSettings.riskAlertRadiusMeters },
                            set: { status.dashNavSettings.riskAlertRadiusMeters = $0 }
                        ),
                        in: 500...2000,
                        step: 250
                    )
                }
            } header: {
                Text("Geral")
            } footer: {
                Text("Exibe um banner de alerta no topo do painel e avisa por voz quando você se aproximar de uma área de risco ou ocorrência ativa.")
            }

            Section {
                LabeledContent("Áreas carregadas", value: "\(status.riskZoneStore.zones.count)")
                if let file = status.riskZoneStore.sourceFileName {
                    LabeledContent("Arquivo", value: file)
                }
                Button {
                    showImporter = true
                } label: {
                    Label("Importar mapa (.geojson / .kml)", systemImage: "square.and.arrow.down")
                }
                if !status.riskZoneStore.zones.isEmpty {
                    Button(role: .destructive) {
                        status.riskZoneStore.clear()
                        status.syncRiskLayerToMapAndLoop()
                        importMessage = "Áreas removidas."
                        importIsError = false
                    } label: {
                        Label("Limpar áreas importadas", systemImage: "trash")
                    }
                }
                if let msg = importMessage {
                    Text(msg)
                        .font(.footnote)
                        .foregroundStyle(importIsError ? .red : .green)
                }
            } header: {
                Text("Áreas de risco (GeoJSON / KML)")
            } footer: {
                Text("Importe qualquer arquivo público .geojson ou .kml com polígonos de áreas de risco (ex.: bases abertas como GENI/UFF). As áreas aparecem em vermelho translúcido no painel.")
            }

            Section {
                Toggle("Fogo Cruzado em tempo real (RJ)", isOn: Binding(
                    get: { status.dashNavSettings.fogoCruzadoEnabled },
                    set: {
                        status.dashNavSettings.fogoCruzadoEnabled = $0
                        status.syncRiskLayerToMapAndLoop()
                        if $0 {
                            Task { await status.refreshFogoCruzadoNow() }
                        }
                    }
                ))
                TextField("E-mail da API Fogo Cruzado", text: $fcEmail)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.emailAddress)
                SecureField("Senha da API", text: $fcPassword)

                Button {
                    Task { await saveAndTestFogoCruzado() }
                } label: {
                    HStack {
                        Label("Salvar e testar conexão", systemImage: "antenna.radiowaves.left.and.right")
                        if testingFC {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(testingFC || fcEmail.trimmingCharacters(in: .whitespaces).isEmpty || fcPassword.isEmpty)

                if let fcStatus {
                    Text(fcStatus)
                        .font(.footnote)
                        .foregroundStyle(fcIsError ? .red : .green)
                }
                if let synced = status.lastFogoCruzadoSync {
                    LabeledContent("Ocorrências ativas (3h)", value: "\(status.liveRiskIncidents.count)")
                    LabeledContent("Última consulta", value: synced.formatted(date: .omitted, time: .shortened))
                }
                Link("Solicitar acesso gratuito à API (fogocruzado.org.br)",
                     destination: URL(string: "https://api.fogocruzado.org.br")!)
                    .font(.footnote)
            } header: {
                Text("Ocorrências ao vivo (Fogo Cruzado)")
            } footer: {
                Text("Consulta a API oficial v2.0 do Instituto Fogo Cruzado (tiroteios e operações policiais nas últimas 3h no RJ). Suas credenciais ficam salvas apenas no Keychain do iPhone.")
            }
        }
        .stitchCockpitForm()
        .navigationTitle("Alertas de risco (RJ)")
        .onAppear {
            if let creds = FogoCruzadoKeychain.load() {
                fcEmail = creds.email
                fcPassword = creds.password
            }
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: Self.supportedRiskTypes) { result in
            switch result {
            case .success(let url):
                do {
                    let count = try status.riskZoneStore.importFile(at: url)
                    status.syncRiskLayerToMapAndLoop()
                    importMessage = "\(count) áreas importadas de \(url.lastPathComponent)."
                    importIsError = false
                } catch {
                    importMessage = error.localizedDescription
                    importIsError = true
                }
            case .failure(let err):
                importMessage = err.localizedDescription
                importIsError = true
            }
        }
    }

    private func saveAndTestFogoCruzado() async {
        testingFC = true
        fcStatus = nil
        defer { testingFC = false }
        let cleanEmail = fcEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        FogoCruzadoKeychain.save(email: cleanEmail, password: fcPassword)
        do {
            let count24h = try await FogoCruzadoService.shared.testCredentials(
                email: cleanEmail, password: fcPassword)
            status.dashNavSettings.fogoCruzadoEnabled = true
            await status.refreshFogoCruzadoNow()
            fcStatus = "Conectado! \(count24h) ocorrências nas últimas 24h no RJ."
            fcIsError = false
        } catch {
            fcStatus = error.localizedDescription
            fcIsError = true
        }
    }
}

/// Settings → Spotify (Joystick): OAuth 2.0 PKCE setup + live test controls.
private struct SpotifySettings: View {
    @Environment(AppStatus.self) private var status

    @State private var clientID = ""
    @State private var connecting = false
    @State private var feedback: String?
    @State private var feedbackIsError = false
    @State private var copiedURI = false

    private var spotify: SpotifyClient { status.dashMediaControl.spotify }

    var body: some View {
        Form {
            Section {
                LabeledContent("Status") {
                    Text(spotify.isConnected ? "Conectado" : "Desconectado")
                        .foregroundStyle(spotify.isConnected ? .green : .secondary)
                        .fontWeight(.semibold)
                }

                Toggle(isOn: Binding(
                    get: { status.dashNavSettings.musicMapCardEnabled },
                    set: { status.dashNavSettings.musicMapCardEnabled = $0 }
                )) {
                    Label("Mostrar capa e música no mapa (6s)", systemImage: "rectangle.topthird.inset.filled")
                }

                if spotify.isConnected {
                    if let track = spotify.currentTrack {
                        HStack(spacing: 10) {
                            #if canImport(UIKit)
                            if let cg = spotify.currentArtworkImage {
                                Image(uiImage: UIImage(cgImage: cg))
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 44, height: 44)
                                    .clipShape(.rect(cornerRadius: 8))
                            }
                            #endif
                            VStack(alignment: .leading, spacing: 3) {
                                Label(track.title.isEmpty ? "Sem título" : track.title,
                                      systemImage: track.playing ? "play.circle.fill" : "pause.circle.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                if !track.artist.isEmpty {
                                    Text(track.artist)
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    } else {
                        Text("Nenhuma música tocando no Spotify agora.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 16) {
                        Button {
                            status.dashMediaControl.skipToPrevious()
                        } label: {
                            Image(systemName: "backward.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)

                        Button {
                            status.dashMediaControl.togglePlayPause()
                        } label: {
                            Image(systemName: spotify.currentTrack?.playing == true ? "pause.fill" : "play.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            status.dashMediaControl.skipToNext()
                        } label: {
                            Image(systemName: "forward.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.vertical, 4)

                    Button {
                        Task { await spotify.refreshNowPlaying() }
                    } label: {
                        Label("Atualizar música agora", systemImage: "arrow.clockwise")
                    }

                    Button(role: .destructive) {
                        spotify.disconnect()
                        feedback = "Spotify desconectado."
                        feedbackIsError = false
                    } label: {
                        Label("Desconectar Spotify", systemImage: "xmark.circle")
                    }
                }
            } header: {
                Text("Controle pelo joystick")
            } footer: {
                Text("Direto na tela do mapa: Baixo = Próxima música · Clique = Play/Pause · Esq/Dir = Zoom. A capa do álbum e o nome da música aparecem por 6 segundos no topo do mapa ao trocar de faixa e depois recolhem automaticamente (requer Spotify Premium).")
            }

            Section {
                TextField("Spotify Client ID", text: $clientID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Redirect URI")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(SpotifyClient.redirectURI)
                            .font(.caption.monospaced())
                    }
                    Spacer()
                    Button(copiedURI ? "Copiado!" : "Copiar") {
                        #if canImport(UIKit)
                        UIPasteboard.general.string = SpotifyClient.redirectURI
                        copiedURI = true
                        #endif
                    }
                    .buttonStyle(.borderless)
                }

                Button {
                    Task { await connectSpotify() }
                } label: {
                    HStack {
                        Label(spotify.isConnected ? "Reconectar com Spotify" : "Conectar com Spotify",
                              systemImage: "person.badge.key.fill")
                        if connecting {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(connecting || clientID.trimmingCharacters(in: .whitespaces).isEmpty)

                if let msg = feedback ?? spotify.lastError {
                    Text(msg)
                        .font(.footnote)
                        .foregroundStyle((feedback != nil ? feedbackIsError : true) ? .red : .green)
                }

                Link("Abrir Spotify Developer Dashboard",
                     destination: URL(string: "https://developer.spotify.com/dashboard")!)
                    .font(.footnote)
            } header: {
                Text("Configuração gratuita (OAuth PKCE)")
            } footer: {
                Text("1. Crie um app grátis no Spotify Developer Dashboard.\n2. Adicione o Redirect URI acima nas configurações do app.\n3. Cole o Client ID aqui e toque em Conectar com Spotify.")
            }
        }
        .stitchCockpitForm()
        .navigationTitle("Spotify (Joystick)")
        .onAppear {
            if clientID.isEmpty, !spotify.savedClientID.isEmpty {
                clientID = spotify.savedClientID
            }
            if spotify.isConnected {
                Task { await spotify.refreshNowPlaying() }
            }
        }
    }

    private func connectSpotify() async {
        connecting = true
        feedback = nil
        defer { connecting = false }
        do {
            try await spotify.connect(clientID: clientID)
            feedback = "Spotify conectado com sucesso!"
            feedbackIsError = false
        } catch {
            feedback = error.localizedDescription
            feedbackIsError = true
        }
    }
}

/// Settings → About: version, bug report, permissions.
private struct AboutSettings: View {
    @Environment(AppStatus.self) private var status

    /// Presents the permissions checklist sheet.
    @State private var showPermissions = false
    @State private var showWhatsNew = false

    var body: some View {
        Form {
            Section("Sobre") {
                // "1.1.0 · abc1234": marketing version, then the short git
                // commit SHA stamped by tools/stamp-git-sha.sh (the commit
                // names the build; the exported log still carries the number).
                LabeledContent("Versão", value: "\(status.buildVersion) · \(status.buildCommitSHA)")
                Link(destination: URL(string: "https://github.com/kolaCZek/TripperDashPlusPlus/issues/new")!) {
                    Label("Reportar problema", systemImage: "ladybug")
                }
                Button {
                    showPermissions = true
                } label: {
                    Label("Verificar permissões", systemImage: "checkmark.shield")
                }
                Button {
                    WhatsNew.markSeen()   // read here: don't show it again at launch
                    showWhatsNew = true
                } label: {
                    Label("Novidades da versão \(WhatsNew.version)", systemImage: "sparkles")
                }
            }
        }
        .stitchCockpitForm()
        .navigationTitle("Sobre")
        .sheet(isPresented: $showPermissions) {
            PermissionsView()
        }
        .sheet(isPresented: $showWhatsNew) {
            WhatsNewView()
        }
    }
}

/// Settings cell that shows the total on-disk cache footprint (map tiles
/// + speed-limit + speed-camera data) and offers a single "Clear cache"
/// button that wipes all three. Kept as its own `View` (not inlined) so
/// the `@State` for the stats stays scoped — the parent Form re-renders
/// constantly when other settings change and we don't want every
/// keystroke to trigger another disk walk.
private struct MapCacheSection: View {
    @State private var stats: (count: Int, bytes: Int) = (0, 0)
    @State private var isClearing = false

    var body: some View {
        Section("Cache") {
            // One row for the whole on-disk footprint: OSM tiles plus the
            // RideAlerts JSON caches (speed limits + cameras). They all
            // live under Caches/ and are all safe to drop — the app just
            // re-fetches on the next ride.
            LabeledContent("Dados em cache") {
                statsView(stats)
            }
            Button(role: .destructive) {
                Task {
                    isClearing = true
                    // Clear all three caches. Map tiles are the bulk;
                    // clearing the speed-limit cache is also what fixes a
                    // stale pre-shadow-guard entry still showing a phantom
                    // limit (e.g. a 90 on a 50 street).
                    await TileDiskCache.shared.clearAll()
                    await SpeedLimitService.shared.clearDiskCache()
                    await SpeedCameraService.shared.clearDiskCache()
                    await refresh()
                    isClearing = false
                }
            } label: {
                Label("Limpar cache", systemImage: "trash")
            }
            .disabled(isClearing || stats.bytes == 0)
        }
        .task {
            // First appearance: load real numbers (the stats calls are
            // actor-isolated, so the walks don't block the main thread).
            await refresh()
        }
    }

    @ViewBuilder
    private func statsView(_ s: (count: Int, bytes: Int)) -> some View {
        if isClearing {
            ProgressView()
        } else {
            Text(formatStats(s))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private func refresh() async {
        // Sum all three on-disk caches so the row reflects the true
        // footprint and the button enables whenever ANY cache has data
        // (not just map tiles).
        let tiles = await TileDiskCache.shared.statsAll()
        let limits = await SpeedLimitService.shared.diskCacheStats()
        let cameras = await SpeedCameraService.shared.diskCacheStats()
        stats = (count: tiles.count + limits.count + cameras.count,
                 bytes: tiles.bytes + limits.bytes + cameras.bytes)
    }

    /// Built once, not per render (main-actor-isolated like the view).
    private static let byteFormatter: ByteCountFormatter = {
        let fmt = ByteCountFormatter()
        fmt.allowedUnits = [.useKB, .useMB]
        fmt.countStyle = .file
        return fmt
    }()

    private func formatStats(_ s: (count: Int, bytes: Int)) -> String {
        if s.count == 0 { return "Vazio" }
        let files = s.count == 1 ? "1 arquivo" : "\(s.count) arquivos"
        return "\(files) • \(Self.byteFormatter.string(fromByteCount: Int64(s.bytes)))"
    }
}

/// "Export log" (Debug and TestFlight builds only): the app's own log lines (every subsystem starting
/// with `eu.kolaczek`, info level and up) since this launch, as a text file for
/// the share sheet — so a rider can send a field log without a Mac.
/// iOS only lets an app read its current process's entries, so this must
/// be done before the app is quit or killed. `OSLogPreferences` in
/// Info.plist persists the info level, so a long ride isn't rolled out of
/// the memory buffer.
private struct LogExportSection: View {
    @State private var exportURL: URL?
    @State private var isPreparing = false
    @State private var failed = false

    /// Debug build, or a build that StoreKit says isn't from the App Store
    /// (TestFlight and App Review = `.sandbox`; a development-signed build =
    /// `.sandbox`, or `.xcode` with a StoreKit config). No answer (no App
    /// Store account, offline first launch) = hidden; `.task` asks again the
    /// next time Settings opens. The StoreKit check is its own function so
    /// it compiles in Debug too (CI builds Debug only) without a "will never
    /// be executed" warning there.
    nonisolated static func isAvailable() async -> Bool {
        #if DEBUG
        return true
        #else
        return await isNotAppStoreBuild()
        #endif
    }

    nonisolated private static func isNotAppStoreBuild() async -> Bool {
        // Unverified payload is fine: it only shows a button.
        guard let result = try? await AppTransaction.shared else { return false }
        return result.unsafePayloadValue.environment != .production
    }

    var body: some View {
        Section {
            if let url = exportURL {
                ShareLink(item: url) {
                    Label("Share log", systemImage: "square.and.arrow.up")
                }
            } else {
                Button {
                    Task {
                        isPreparing = true
                        exportURL = await Self.writeLog()
                        failed = exportURL == nil
                        isPreparing = false
                    }
                } label: {
                    // Reading a long ride's log takes a while: show it's working.
                    Label {
                        Text(isPreparing ? "Preparing log…" : "Export log")
                    } icon: {
                        if isPreparing { ProgressView() } else { Image(systemName: "doc.text") }
                    }
                }
                .disabled(isPreparing)
            }
        } header: {
            Text("Diagnostics")
        } footer: {
            Text(failed
                 ? "Couldn't read the log."
                 : "Everything the app logged since it was last launched, including destination and street names and Wi-Fi network names. Export it before you close the app.")
        }
    }

    /// Reads and formats off main: a ride's worth of entries takes a while.
    @concurrent nonisolated private static func writeLog() async -> URL? {
        do {
            let store = try OSLogStore(scope: .currentProcessIdentifier)
            let fmt = DateFormatter()
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "HH:mm:ss.SSS"
            var text = ""
            var read = 0
            // Filtered here, not with an NSPredicate: iOS's OSLogStore doesn't
            // reliably honour a subsystem predicate (FB8518539) and returned
            // nothing at all, so the export was an empty file.
            for case let entry as OSLogEntryLog in try store.getEntries() {
                read += 1
                guard entry.subsystem.hasPrefix("eu.kolaczek") else { continue }
                text += "\(fmt.string(from: entry.date)) [\(entry.category)] \(entry.composedMessage)\n"
            }
            // Never an empty file again: if it's short, this says whether iOS
            // gave us nothing or none of it was ours.
            let info = Bundle.main.infoDictionary
            text = "AltaRota \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?")), "
                + "iOS \(ProcessInfo.processInfo.operatingSystemVersionString), "
                + "\(read) log entries read\n" + text
            fmt.dateFormat = "yyyy-MM-dd-HHmm"
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("TripperDashPP-log-\(fmt.string(from: Date())).txt")
            try Data(text.utf8).write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}

/// "What's new" sheet: shown once per minor version (1.2.0 and 1.2.1 share
/// one) to riders updating from an earlier version, never after a fresh
/// install. Lives here to avoid a new file in the hand-kept project file.
enum WhatsNew {
    /// Minor version the text below describes. A sheet whose text is for
    /// another version never shows (`test_whats_new.py` pins this to the
    /// app's marketing version, so a new minor release must update it).
    nonisolated static let version = "1.3"
    private static let seenKey = "whatsNew.lastSeen"
    /// Set once in `App.init` (before this launch can save a bike or a
    /// setting), cleared when the sheet is shown, or deferred to the next
    /// launch (not marked seen) by a URL or Siri/Shortcuts launch.
    static var pending = false

    nonisolated static func minor(_ v: String) -> String {
        v.split(separator: ".").prefix(2).joined(separator: ".")
    }

    nonisolated static func shouldShow(current: String, lastSeen: String?,
                                       existingUser: Bool, text: String = version) -> Bool {
        let m = minor(current)
        return m == text && lastSeen != m && (lastSeen != nil || existingUser)
    }

    /// Decide at launch. A rider who never saw any sheet counts as updating
    /// when an earlier version left a bike, a setting or a ride behind.
    /// ponytail: a 1.1 rider with none of those gets no sheet; fine, they
    /// have nothing to compare with.
    static func evaluate(_ d: UserDefaults = .standard,
                         current: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") -> Bool {
        let existing = ["SavedBikes.v1", "dashNavSettings.v11", "mapStyleSettings.v1", "RideStats.lastRide.v1"]
            .contains { d.object(forKey: $0) != nil }
        let show = shouldShow(current: current, lastSeen: d.string(forKey: seenKey), existingUser: existing)
        // Fresh install or already seen: this version's sheet never shows.
        if !show { d.set(minor(current), forKey: seenKey) }
        return show
    }

    static func markSeen() {
        pending = false
        UserDefaults.standard.set(version, forKey: seenKey)
    }
}

struct WhatsNewView: View {
    @Environment(\.dismiss) private var dismiss

    private let items: [(icon: String, title: String, text: String)] = [
        ("exclamationmark.triangle", "Road hazards",
         "Speed bumps, railway crossings, fords, warning signs (falling rocks, slippery road, animals), toll booths and border crossings on your route, on the dash map and, with voice guidance on, spoken. In free ride, railway crossings, fords, toll booths and borders around you. Settings → Navigation → Alerts."),
    ]

    var body: some View {
        NavigationStack {
            List {
                ForEach(items.indices, id: \.self) { i in
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(items[i].title).font(.headline)
                            Text(items[i].text).font(.subheadline).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: items[i].icon)
                    }
                    .padding(.vertical, 4)
                }
                Link(destination: URL(string: "https://tripperdash.kolaczek.cz/changelog")!) {
                    Label("Full changelog", systemImage: "list.bullet.rectangle")
                }
            }
            .navigationTitle("What's new in \(WhatsNew.version)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Got it") { dismiss() }
                }
            }
        }
    }
}

#Preview {
    NavigationStack { StreamingView() }
        .environment(AppStatus())
}
