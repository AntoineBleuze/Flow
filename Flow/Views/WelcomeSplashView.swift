import SwiftUI

/// Écran d'accueil au démarrage présentant les fonctionnalités principales de Flow.
struct WelcomeSplashView: View {
    @Binding var isPresented: Bool
    @Environment(\.colorScheme) private var colorScheme
    @State private var currentPage: Int = 0
    @State private var isExiting: Bool = false

    private struct FeaturePage: Identifiable {
        let id: Int
        let icon: String
        let accentColor: Color
        let badge: String
        let title: String
        let subtitle: String
        let highlights: [(icon: String, text: String)]
    }

    private let pages: [FeaturePage] = [
        FeaturePage(
            id: 0,
            icon: "tram.fill",
            accentColor: Color(hex: "007AFF"),
            badge: "Île-de-France Mobilités",
            title: "Bienvenue dans Flow",
            subtitle: "Votre compagnon de mobilité fluide pour le Métro, le RER, le Tramway et le Transilien en temps réel.",
            highlights: [
                ("map.fill", "Carte interactive du réseau francilien et stations à proximité"),
                ("clock.arrow.circlepath", "Prochains passages en direct et correspondances optimisées"),
                ("sparkles", "Interface Liquid Glass conçue pour iPhone, iPhone Duo et Mac")
            ]
        ),
        FeaturePage(
            id: 1,
            icon: "point.topleft.down.to.point.bottomright.curvepath.fill",
            accentColor: Color(hex: "30D158"),
            badge: "Itinéraires & Guidage",
            title: "Trajets intelligents",
            subtitle: "Trouvez le meilleur chemin selon vos préférences et laissez-vous guider de la rue jusqu'au quai.",
            highlights: [
                ("figure.walk", "Meilleure sortie de station recommandée selon votre destination"),
                ("person.3.fill", "Estimation de l'affluence et accessibilité ascenseurs"),
                ("location.north.line.fill", "Navigation pas à pas avec suivi sur l'écran verrouillé")
            ]
        ),
        FeaturePage(
            id: 2,
            icon: "exclamationmark.triangle.fill",
            accentColor: Color(hex: "FF9F0A"),
            badge: "Info Trafic & Alertes",
            title: "Anticipez les imprévus",
            subtitle: "Gardez un œil sur l'état de vos lignes habituelles et recevez l'essentiel sans bruit.",
            highlights: [
                ("bolt.horizontal.fill", "Perturbations et travaux actualisés en temps réel"),
                ("bell.badge.fill", "Liste de surveillance personnalisée pour vos lignes clés"),
                ("star.fill", "Accès rapide à vos stations et trajets favoris")
            ]
        ),
        FeaturePage(
            id: 3,
            icon: "apple.intelligence",
            accentColor: Color(hex: "BF5AF2"),
            badge: "Flow IA • 100 % Local",
            title: "Votre copilote vocal",
            subtitle: "Posez vos questions en langage naturel grâce à Apple Foundation Models, directement sur votre appareil.",
            highlights: [
                ("lock.shield.fill", "Exécution locale privée, sans consommation de quota externe"),
                ("text.bubble.fill", "Calcul d'itinéraires, état du trafic et sorties à la demande"),
                ("iphone.and.arrow.forward", "Continuité Handoff et QR Code entre Mac et iPhone")
            ]
        )
    ]

    private var isLastPage: Bool {
        currentPage >= pages.count - 1
    }

    var body: some View {
        ZStack {
            backgroundLayer

            VStack(spacing: 0) {
                topBar

                pagerContent
                    .frame(maxWidth: 620, maxHeight: .infinity)

                bottomControls
                    .frame(maxWidth: 620)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .scaleEffect(isExiting ? 1.05 : 1.0)
            .opacity(isExiting ? 0.0 : 1.0)
        }
        .opacity(isExiting ? 0.0 : 1.0)
    }

    private var backgroundLayer: some View {
        ZStack {
            (colorScheme == .dark ? Color.black : Color(hex: "F5F7FB"))
                .ignoresSafeArea()

            RadialGradient(
                colors: [
                    pages[currentPage].accentColor.opacity(colorScheme == .dark ? 0.28 : 0.16),
                    .clear
                ],
                center: .top,
                startRadius: 20,
                endRadius: 520
            )
            .ignoresSafeArea()
            .animation(.easeInOut(duration: 0.4), value: currentPage)
        }
    }

    private var topBar: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "waveform.path.ecg")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(pages[currentPage].accentColor)
                Text("Flow")
                    .font(.headline.weight(.bold))
            }

            Spacer()

            Button("Passer") {
                dismissSplash()
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .padding(.top, 8)
    }

    @ViewBuilder
    private var pagerContent: some View {
        #if os(iOS)
        TabView(selection: $currentPage) {
            ForEach(pages) { page in
                pageCard(for: page)
                    .tag(page.id)
                    .padding(.vertical, 12)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        #else
        pageCard(for: pages[currentPage])
            .padding(.vertical, 12)
            .transition(.opacity)
            .id(currentPage)
        #endif
    }

    private func pageCard(for page: FeaturePage) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 24) {
                VStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(page.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.14))
                            .frame(width: 84, height: 84)

                        Image(systemName: page.icon)
                            .font(.system(size: 36, weight: .semibold))
                            .foregroundStyle(page.accentColor)
                    }
                    .padding(.top, 8)

                    Text(page.badge.uppercased())
                        .font(.caption.weight(.bold))
                        .tracking(1.1)
                        .foregroundStyle(page.accentColor)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(page.accentColor.opacity(0.12)))

                    Text(page.title)
                        .font(.system(size: 30, weight: .bold, design: .rounded))
                        .multilineTextAlignment(.center)

                    Text(page.subtitle)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 8)
                }

                VStack(spacing: 12) {
                    ForEach(Array(page.highlights.enumerated()), id: \.offset) { _, item in
                        HStack(alignment: .top, spacing: 14) {
                            Image(systemName: item.icon)
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(page.accentColor)
                                .frame(width: 34, height: 34)
                                .background(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(page.accentColor.opacity(0.12))
                                )

                            Text(item.text)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(14)
                        .background(
                            RoundedRectangle(cornerRadius: FlowTheme.standardCornerRadius, style: .continuous)
                                .fill(FlowTheme.cardBackgroundTint(for: colorScheme))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: FlowTheme.standardCornerRadius, style: .continuous)
                                .stroke(FlowTheme.specularBorder(for: colorScheme), lineWidth: 1)
                        )
                    }
                }
            }
            .padding(20)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: FlowTheme.sheetCornerRadius, style: .continuous))
        }
    }

    private var bottomControls: some View {
        VStack(spacing: 16) {
            HStack(spacing: 8) {
                ForEach(pages) { page in
                    Capsule()
                        .fill(page.id == currentPage ? pages[currentPage].accentColor : Color.secondary.opacity(0.3))
                        .frame(width: page.id == currentPage ? 24 : 8, height: 8)
                        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: currentPage)
                        .onTapGesture {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                currentPage = page.id
                            }
                        }
                }
            }

            HStack(spacing: 12) {
                if currentPage > 0 {
                    Button {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            currentPage -= 1
                        }
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.headline)
                            .frame(width: 48, height: 50)
                    }
                    .buttonStyle(.liquidGlassInteractive)
                }

                Button {
                    if isLastPage {
                        dismissSplash()
                    } else {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            currentPage += 1
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        Text(isLastPage ? "Commencer avec Flow" : "Suivant")
                            .font(.headline.weight(.semibold))
                        Image(systemName: isLastPage ? "arrow.right.circle.fill" : "chevron.right")
                            .font(.headline)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                }
                .buttonStyle(.liquidGlassProminent(tint: pages[currentPage].accentColor))
            }
        }
        .padding(.bottom, 8)
    }

    private func dismissSplash() {
        guard !isExiting else { return }
        withAnimation(.easeInOut(duration: 0.4)) {
            isExiting = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            withAnimation(.easeInOut(duration: 0.25)) {
                isPresented = false
            }
        }
    }
}

#Preview {
    WelcomeSplashView(isPresented: .constant(true))
}
