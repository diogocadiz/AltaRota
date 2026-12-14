# AltaRota (Edição Brasil · Himalayan 450)

> Transmita navegação passo a passo em cores reais do seu iPhone direto para o painel TFT redondo **Royal Enfield Tripper Dash** (**Himalayan 450/750**, **Guerrilla 450** e **Bear 650**) — mesmo com a tela do celular bloqueada no bolso.

[![Licença: PolyForm NC](https://img.shields.io/badge/Licen%C3%A7a-PolyForm%20Noncommercial-blue.svg)](LICENSE)
[![Plataforma: iOS 18.6+](https://img.shields.io/badge/plataforma-iOS%2018.6%2B-blue.svg)]()
[![Moto: Royal Enfield](https://img.shields.io/badge/moto-Royal%20Enfield-red.svg)]()
[![iOS Build](https://github.com/diogocadiz/TripperDashPlusPlus/actions/workflows/ios-build.yml/badge.svg)](https://github.com/diogocadiz/TripperDashPlusPlus/actions/workflows/ios-build.yml)

> Fork personalizado de **[kolaCZek/TripperDashPlusPlus](https://github.com/kolaCZek/TripperDashPlusPlus)**, adaptado para uso pessoal no Brasil com identidade **AltaRota**, interface 100% em português, visual AltaRota + Estilo Apple/Waze, estilos de mapa gratuitos + Google Maps + URL XYZ personalizada, base oficial offline do **MapaRadar** (~40 mil pontos), 18 alertas em Faixa Curva/Reta, pílulas de clima Claro/Escuro, vozes neurais naturais, pré-download offline de rotas, reconexão automática instantânea, Spotify no joystick, WhatsApp e alertas de risco/Fogo Cruzado, e build gratuito para Apple ID pessoal.
>
> Versão original na [App Store](https://apps.apple.com/app/id6801485851) · Site oficial: [tripperdash.kolaczek.cz](https://tripperdash.kolaczek.cz).

---

## O que mudou neste fork em relação ao original?

| Recurso | TripperDash++ Original | Esta Versão Personalizada |
| :--- | :--- | :--- |
| **Idioma do app** | Inglês | **100% em Português (pt-BR)** em todos os menus, abas, avisos no painel, alertas climáticos, resumo de viagem e telas de navegação |
| **Identidade visual (AltaRota)** | Ícone e seta padrão | **Nome `AltaRota` na tela inicial do iPhone, ícone personalizado, tela de abertura (`LaunchLogo`) e marcador exclusivo da moto** no painel e no mapa do iPhone + **feixe de farol aceso** no modo escuro |
| **Visual do mapa e rota** | OSM clássico com rota azul | **Tema Estilo Waze** (modo escuro azul-ardósia com rota roxa neon + modo claro limpo) + opção Clássico |
| **Provedor de mapa** | Apenas OpenStreetMap | **9 opções:** **OpenStreetMap (Padrão)**, **Esri Ruas (Limpo)**, **Esri Noturno (Escuro nativo)**, **Esri Minimalista**, **OSM Clean (Suave)**, **Esri Satélite (Grátis)**, **Google Maps (Ruas / Satélite)** via API 2D oficial e **Personalizado (URL XYZ)** |
| **Mapa offline da rota** | Baixava ~8 km só ao iniciar a navegação | **Pré-download automático da rota inteira** assim que você escolhe o destino, com progresso ao vivo e badge *"Mapa da rota baixado offline"* (cache de 30 dias em todos os mapas gratuitos) |
| **Trânsito ao vivo** | Não tinha | **Trânsito ao vivo** no iPhone (Apple Maps) e nas ruas do painel (**TomTom Traffic Flow** verde/amarelo/vermelho) |
| **Busca por coordenadas e links** | Apenas texto de endereço | Aceita **colar coordenadas decimais** (`-22.9519, -43.2104`), **DMS** (`22°57'06.9"S 43°12'37.8"W`) e **links curtos do Google/Apple Maps** (`maps.app.goo.gl`) direto na barra de busca |
| **Inclinação 3D** | Fixa (liga/desliga em 55°) | **Slider ajustável de 15° a 55°** nos Ajustes |
| **Layout do painel redondo** | Bola fixa da moto na esquerda + placa na direita | **Laterais livres**, pílula compacta de ETA no rodapé esquerdo, **barra dourada inferior com o nome da rua atual** e **barra de progresso elevada** sem sobrepor o nome da rua |
| **Avisos de curva** | Presos na bola lateral esquerda | **Modal Meia-Lua** centralizado que desce suavemente do topo curvo do painel quando falta ≤ 500 m (ou 5 s na troca de rua) e recolhe nas retas |
| **Radares e base oficial MapaRadar** | Apenas OSM genérico + voz robótica | **Importador nativo 100% offline da base oficial `maparadar.com`** (`.txt` iGO / `.gpx` / `.kml`, suportando ~40.000 pontos do Brasil com prioridade em 80 m sobre o OSM), **7 categorias com ícones oficiais do MapaRadar**, **bipes progressivos** e **Meia-Lua persistente** com contador em metros em tempo real |
| **Voz dos avisos** | Voz sintética padrão do iOS | **Vozes neurais naturais pt-BR embutidas** com escolha entre **Francisca** e **Antônio** e frases específicas para cada um dos 7 tipos do MapaRadar + velocidades (30–120 km/h) |
| **Alertas de clima e pôr do sol** | Caixa preta simples em inglês | **Cards verticais 3D compactos** no lado direito do painel (7 ícones 3D: *Tempestade, Chuva, Neblina, Vento, Gelo/Geada, Neve e Pôr do sol*), exibindo **uma pílula por vez** (vermelha para alerta crítico ou âmbar para atenção) + distância pela rota em pt-BR |
| **Áreas de risco e tiroteios (RJ)** | Não tinha | **Integração com Fogo Cruzado API v2.0 + polígonos GeoJSON/KML** com **Modal Meia-Lua pulsante** (Tiroteio / Op. Policial / Área de Risco) + aviso de voz em pt-BR |
| **Spotify no joystick** | Só Apple Music em tela separada | **Spotify via OAuth PKCE** controlado direto no mapa (**Baixo = Próxima**, **Clique = Play/Pause**) + **Meia-Lua verde de 6 s** com capa do álbum, música e artista |
| **Notificações do WhatsApp** | Não tinha | **Meia-Lua verde de 6 s** com remetente e prévia da mensagem (via Atalhos do iOS `tripperdash://notify` + botão de teste) |
| **Reconexão automática na moto** | Dependente de `HotspotConfiguration` | **Reconexão instantânea automática** ao ligar a moto detectando a sub-rede `192.168.1.x` em `en0` mesmo com IP manual sem roteador |
| **Busca rápida de POIs** | Busca comum de endereço | **Atalhos rápidos de Postos de gasolina, Restaurantes e Cafés** |
| **Instalação sem conta paga Apple** | Exigia Apple Developer pago (US$ 99/ano) | **Build automático de `.ipa` no GitHub Actions (`macos-15`)** + *fallback* para Wi-Fi manual usando **Apple ID gratuito** |

---

## O que é o TripperDash++?

O painel **Royal Enfield Tripper Dash** original — a tela TFT redonda equipada nas **Himalayan 450/750**, **Guerrilla 450** e **Bear 650** — possui decodificador de vídeo H.264 em hardware em resolução **526×300**. Porém, o aplicativo oficial da Royal Enfield transmite um mapa de baixo bitrate e interrompe a transmissão assim que a tela do iPhone é bloqueada.

Este projeto substitui essa transmissão por um pipeline completo de navegação no iPhone: renderiza o mapa em cores reais, codifica em **H.264 Baseline @ 4 fps / 526×300 (512 kbps)** via VideoToolbox e envia por RTP/UDP pelo Wi-Fi local da moto (`192.168.1.1`) — tudo funcionando **mesmo com o iPhone bloqueado no bolso ou na bolsa de tanque**.

> **Não confundir** com o pequeno **Tripper Navigation Pod** (setinha) das Meteor 350 / Classic 350 / Hunter 350 / Shotgun 650 / Super Meteor 650 — aquele usa outra tela e outro protocolo. Este projeto é para o **Tripper Dash** grande com mapa completo.

Projeto irmão de engenharia reversa do protocolo K1G (Python): **[kolaCZek/better-dash](https://github.com/kolaCZek/better-dash)**.

---

## Principais Recursos

- **Transmissão com a tela bloqueada:** mapa completo contínuo no TFT com o celular travado no bolso, usando pré-renderização em CPU (`CGContext` + `Accelerate/vImage`) mantida ativa via atualizações de localização em segundo plano (`CoreLocation`).
- **Pré-download automático da rota inteira:** ao pesquisar um destino e calcular a rota, o app baixa automaticamente todos os blocos do mapa do trajeto para o cache local do iPhone (30 dias de validade), exibindo o progresso no topo da tela.
- **Múltiplos provedores de mapa:** **OpenStreetMap**, **Esri Ruas (Limpo)**, **Esri Noturno (Escuro nativo)**, **Esri Minimalista**, **OSM Clean (Suave)**, **Esri Satélite (Grátis)**, **Google Maps Ruas/Satélite** (API 2D oficial — 100 mil blocos grátis/mês) e **URL XYZ personalizada**.
- **Tema Waze + Claro / Escuro / Automático (pelo sol):** paleta noturna azul-ardósia com rota roxa neon e modo claro limpo; no modo Automático alterna conforme o nascer e pôr do sol do seu GPS.
- **Interface Meia-Lua unificada:** alertas de risco/Fogo Cruzado, radares/fiscalizações do MapaRadar, curvas, notificações do WhatsApp e trocas de música do Spotify descem de forma fluida acompanhando a curvatura superior do painel redondo com hierarquia de prioridade.
- **Base oficial do MapaRadar 100% offline:** importe diretamente o arquivo exportado de `maparadar.com` (`.txt` iGO / `.gpx` / `.kml`) em **Ajustes → Navegação e alertas → Base oficial MapaRadar (Brasil)**; o leitor linear importa quase 40.000 pontos do Brasil em fração de segundo e combina sem duplicatas com o OpenStreetMap.
- **Cards 3D de clima e pôr do sol:** previsão de tempestade, chuva, neblina, vento forte/lateral, geada, neve e pôr do sol ao longo da rota via Open-Meteo (sem chave), exibidos em cards verticais 3D compactos no lado direito do painel com pílula crítica (vermelha) ou atenção (âmbar) e distância em km/m.
- **Vozes neurais pt-BR (Francisca e Antônio):** avisos naturais e distintos para Radar Fixo, Radar Móvel, Semáforo c/ Câmera, Semáforo c/ Radar, Polícia Rodoviária, Pedágio, Lombada, limites de velocidade e áreas de risco, reduzindo suavemente o volume da música (*audio ducking*) sem pausá-la.
- **Rotas salvas, GPX e coordenadas diretas:** salve rotas planejadas, cole coordenadas do Google Maps ou importe arquivos `.gpx` de outros apps (Kurviger, Calimoto, Google/Apple Maps) e edite paradas sem encerrar a navegação.
- **Espelhamento de chamadas e status do celular:** bateria, carregamento, sinal, GPS e cartão de chamada recebida espelhados no painel; controle de mídia via joystick da moto para **Spotify** e **Apple Music**.
- **Computador de bordo e Modo Demonstração:** histórico GPS dos últimos 30 dias e simulador do painel redondo direto na tela do iPhone em **Ajustes → Motos → Modo Demo** sem precisar ligar a moto.

---

## Stack Técnica

- **Swift 6 toolchain** (modo Swift 5) · **SwiftUI / UIKit** · **iOS 18.6+** · **Xcode 26**
- Frameworks nativos Apple: `Network`, `VideoToolbox`, `Security`, `CoreLocation`, `MapKit`, `Accelerate`/`vImage`, `AVFoundation`, `AuthenticationServices` (Spotify PKCE), `CallKit`, `MediaPlayer`, `NetworkExtension`, `ActivityKit`/`WidgetKit`, `AppIntents`
- Dados de viagem sem conta obrigatória: OpenStreetMap / Esri ArcGIS (Ruas, Noturno, Minimalista, Satélite), Apple MapKit + Photon (busca), Open-Meteo (clima), Overpass/OSM + importador offline MapaRadar (radares e fiscalizações)
- Integrações opcionais por chave/OAuth: TomTom Traffic Flow (trânsito ao vivo no painel), Google 2D Map Tiles API (Google Maps Ruas/Satélite), Fogo Cruzado API v2.0 (ocorrências em tempo real RJ), Spotify Web API PKCE (capa + joystick)
- **Zero** dependências Swift Package Manager (SPM) de terceiros

---

## Como funciona a arquitetura

O iPhone opera em duas redes simultaneamente: o **Wi-Fi do Tripper Dash** (sem internet, usado apenas para UDP em `192.168.1.1`) e os **dados móveis 4G/5G** (usados para mapas, rotas, radares, trânsito e Spotify). Ao planejar uma rota, o app já baixa os blocos de mapa em disco (`TileDiskCache`); durante a pilotagem (mesmo em segundo plano), compõe cada quadro `526×300` em CPU a 4 fps, codifica em H.264 Baseline (`512 kbps`) via VideoToolbox e envia em pacotes RTP FU-A para `192.168.1.1:5000`, enquanto o plano de controle K1G (handshake RSA, heartbeats de 1 Hz, chamadas e botões do joystick) trafega em UDP (`:2000` / `:2002`).

---

## Como compilar e instalar no iPhone

### Opção 1: Grátis com Apple ID comum (sem Mac e sem conta Apple Developer paga)

Este fork já inclui o workflow **[`.github/workflows/ios-build.yml`](.github/workflows/ios-build.yml)** que compila no GitHub Actions (`macos-26-intel`) e gera o artefato **`AltaRota-sideload.ipa`** (sem os entitlements pagos e consumindo apenas 1 dos 3 App IDs da conta gratuita):

1. Baixe o artefato **`AltaRota-sideload-ipa`** na aba **Actions** do repositório.
2. Conecte o iPhone via cabo USB (com **Modo Desenvolvedor** ativado em *Ajustes → Privacidade e Segurança → Modo Desenvolvedor*).
3. Instale o `.ipa` usando o **[Impactor](https://github.com/khcrysalis/Impactor)** (Linux/Windows/macOS), AltStore ou SideStore com qualquer Apple ID gratuito (pode ser uma conta secundária com 2FA ativo).
4. No iPhone, vá em **Ajustes → Geral → Gestão de VPN e Dispositivo** → toque no seu Apple ID → **Confiar**.
5. *(Renovação a cada 7 dias na conta gratuita: basta reinstalar o `.ipa` por cima sem perder dados.)*

#### Dica importante na moto (Wi-Fi da Himalayan + 4G/5G ao mesmo tempo)
Como a conta gratuita não possui o entitlement `HotspotConfiguration`, conecte manualmente uma vez no Wi-Fi da moto (*Ajustes → Wi-Fi*, senha padrão `12345678`) e configure o IP manual para que o iOS mantenha o 4G/5G ativo enquanto projeta no painel:
1. Toque no ícone **(i)** ao lado do Wi-Fi da Himalayan → **Configurar IP → Manual**.
2. **Endereço IP:** `192.168.1.100` (ou o mesmo `192.168.1.x` recebido no Automático).
3. **Máscara de Sub-rede:** `255.255.255.0`.
4. **Roteador:** **deixe em branco** e toque em **Salvar**.

### Opção 2: Com Mac + conta Apple Developer paga (US$ 99/ano)

```sh
git clone https://github.com/diogocadiz/TripperDashPlusPlus.git
cd TripperDashPlusPlus
open TripperDashPP/TripperDashPP.xcodeproj
# 1. Faça login com sua conta Apple Developer paga (Xcode → Settings → Accounts)
# 2. Defina um Bundle ID único (ex.: br.SEUNOME.TripperDashPP)
# 3. Compile e execute direto no iPhone (o simulador não acessa o Wi-Fi da moto)
```

---

## Configuração rápida das integrações opcionais

- **Base oficial MapaRadar (Brasil, 100% offline):** acesse [maparadar.com](https://maparadar.com) → **Exportar** → escolha **iGO / iGO Primo (`speedcam.txt`)**, **GPX** ou **KML**, e importe o arquivo em **Ajustes → Navegação e alertas → Base oficial MapaRadar (Brasil)**.
- **Spotify no joystick:** crie um app gratuito em [developer.spotify.com/dashboard](https://developer.spotify.com/dashboard), adicione exatamente `tripperdash://spotify-callback` em **Redirect URIs**, marque **Web API**, copie o **Client ID** e cole em **Ajustes → Música / Spotify** no app. *(Pular/pausar pela API exige Spotify Premium.)*
- **Trânsito ao vivo no painel:** crie uma chave gratuita em [developer.tomtom.com](https://developer.tomtom.com) (2.500 req/dia grátis) e cole em **Ajustes → Estilo do mapa → Trânsito ao vivo**.
- **Google Maps no painel:** ative a **Map Tiles API** no Google Cloud Console (100.000 blocos 2D grátis/mês) e cole a chave em **Ajustes → Estilo do mapa → Provedor de mapa**.
- **Ocorrências ao vivo (Fogo Cruzado RJ) e áreas de risco:** solicite acesso gratuito em [api.fogocruzado.org.br](https://api.fogocruzado.org.br) e configure em **Ajustes → Alertas de risco (RJ)** (também aceita polígonos públicos `.geojson` / `.kml`).
- **Notificações do WhatsApp na Meia-Lua:** ative em **Ajustes → Tela do painel → Notificações** e configure uma automação no app **Atalhos** do iOS abrindo `tripperdash://notify?app=whatsapp&sender=...&text=...` (ou use o botão interno de teste).

---

## Testando sem a moto (`fake_dash`)

A pasta `tools/fake_dash/` traz um emulador Python/Docker do painel (controle K1G em UDP/2000 + recepção H.264 RTP em UDP/5000):

```sh
make fake-dash-up      # inicia o emulador
make fake-dash-logs    # acompanha handshake e heartbeats
make fake-dash-test    # executa a suíte pytest
make fake-dash-down    # encerra
```

> ⚠️ O `fake_dash` serve para testes de fluxo, mas é permissivo e aceita pacotes que o painel real rejeita. A referência oficial de protocolo continua sendo o [better-dash](https://github.com/kolaCZek/better-dash).

---

## Atalhos e Siri

O app expõe ações nativas no app **Atalhos** e na **Siri**:
- **Start Free Ride** (iniciar pilotagem livre ao conectar no Wi-Fi da moto)
- **Navigate to Favorite** (Casa, Trabalho ou qualquer favorito)
- **Ride Saved Route** (navegar rota salva)
- **Navigate to Place** (buscar e navegar até um local)
- **Stop Ride** (encerrar viagem) e **Ride Status** (distância/tempo restantes)

---

## Compatibilidade

Compatível com o painel TFT redondo **Tripper Dash** (com mapa):
- ✅ **Royal Enfield Himalayan 450** (2023+) e **Himalayan 750**
- ✅ **Royal Enfield Guerrilla 450** (2024+)
- ✅ **Royal Enfield Bear 650** (2024+)

**Não compatível:** pequeno **Tripper Navigation Pod** (apenas setas) das Meteor 350, Classic 350, Hunter 350, Shotgun 650 e Super Meteor 650.

---

## Avisos Legais e Segurança

- Implementação interoperável feita do zero para comunicação com o Tripper Dash. **Não é afiliado, endossado nem aprovado pela Royal Enfield ou Eicher Motors.**
- **Não mexa no celular enquanto pilota.** Planeje a rota parado e olhe apenas rapidamente para o painel.
- **Use por sua conta e risco**, sem garantias (consulte [LICENSE](LICENSE)).

---

## Apoie o projeto original

Se o TripperDash++ facilita suas viagens, considere apoiar o autor original Martin Kolací:
- ☕ [GitHub Sponsors (@kolaCZek)](https://github.com/sponsors/kolaCZek)
- [Ko-fi (@kolaczek)](https://ko-fi.com/kolaczek)

## Licença

**[PolyForm Noncommercial 1.0.0](LICENSE)** © 2026 Martin Kolací

O uso **não comercial** — pessoal, hobby, pesquisa e estudo — é gratuito. **O uso comercial (incluindo publicação paga em qualquer loja de aplicativos) requer licença separada do autor original.**
