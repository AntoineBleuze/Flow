import CoreLocation
import SwiftUI

struct CityPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var cityManager = CityManager.shared
    @ObservedObject private var preferences = UserPreferencesManager.shared

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                AccountSheetHeader(
                    title: "Choisir une ville",
                    fontSize: 24,
                    buttonIcon: "xmark",
                    accessibilityLabel: "Fermer"
                ) {
                    dismiss()
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        autoDetectCard

                        VStack(alignment: .leading, spacing: 8) {
                            AccountSectionHeader(title: "Villes françaises couvertes", systemImage: "map.fill")

                            AccountSectionGroup {
                                ForEach(Array(FlowCityId.allCases.enumerated()), id: \.element.id) { index, city in
                                    cityRow(city)
                                    if index < FlowCityId.allCases.count - 1 {
                                        Divider().padding(.leading, 60)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 32)
                }
            }
            .liquidGlassBackground()
            .toolbar(.hidden, for: .navigationBar)
        }
        .liquidGlassSheet()
    }

    private var autoDetectCard: some View {
        AccountSectionGroup {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: Binding(
                    get: { preferences.autoDetectCity },
                    set: { enabled in
                        preferences.triggerHapticImpact()
                        cityManager.setAutoDetect(enabled)
                    }
                )) {
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.blue.opacity(0.16))
                                .frame(width: 32, height: 32)
                            Image(systemName: "location.fill")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.blue)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Détection automatique (GPS)")
                                .font(.system(.subheadline, design: .rounded).weight(.semibold))
                            Text(autoDetectSubtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .tint(.blue)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
    }

    private var autoDetectSubtitle: String {
        if let detected = cityManager.detectedGPSCity {
            if let dist = cityManager.lastDetectionDistanceKm {
                return String(format: "Détectée : %@ (à %.0f km)", detected.shortName, dist)
            }
            return "Détectée : \(detected.shortName) • \(detected.shortNetworkBadge)"
        }
        return "Bascule automatiquement selon votre position"
    }

    @ViewBuilder
    private func cityRow(_ city: FlowCityId) -> some View {
        let isActive = cityManager.activeCity == city
        let isGPSDetected = cityManager.detectedGPSCity == city

        Button {
            preferences.triggerHapticImpact(1)
            cityManager.selectCityManually(city)
            dismiss()
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(city.accentColor.opacity(0.16))
                        .frame(width: 36, height: 36)
                    Text(city.shortNetworkBadge)
                        .font(.system(size: 10, weight: .heavy, design: .rounded))
                        .foregroundStyle(city.accentColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .padding(.horizontal, 3)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(city.displayName)
                            .font(.system(.subheadline, design: .rounded).weight(.semibold))
                            .foregroundStyle(.primary)

                        if isGPSDetected {
                            Text("GPS")
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                .foregroundStyle(.blue)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.blue.opacity(0.14), in: Capsule())
                        }
                    }

                    Text("\(city.networkName) • \(city.modesSummary)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if isActive {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(city.accentColor)
                        .symbolEffect(.bounce, value: isActive)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
            .animation(FlowMotion.fluid, value: cityManager.activeCity)
        }
        .buttonStyle(.plain)
    }
}

struct DeveloperAPIKeysSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var keyStore = APIKeyStore.shared
    @ObservedObject private var preferences = UserPreferencesManager.shared

    @State private var draftKeys: [FlowAPIKeyIdentifier: String] = [:]
    @State private var savedBadgeIdentifier: FlowAPIKeyIdentifier?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                AccountSheetHeader(
                    title: "Clés API & Open Data",
                    fontSize: 22,
                    buttonIcon: "xmark",
                    accessibilityLabel: "Fermer"
                ) {
                    dismiss()
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        infoBanner

                        ForEach(FlowAPIKeyIdentifier.allCases) { identifier in
                            apiKeyCard(for: identifier)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 32)
                }
            }
            .liquidGlassBackground()
            .toolbar(.hidden, for: .navigationBar)
            .onAppear {
                for id in FlowAPIKeyIdentifier.allCases {
                    draftKeys[id] = keyStore.key(for: id)
                }
            }
        }
        .liquidGlassSheet()
    }

    private var infoBanner: some View {
        AccountSectionGroup {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.green)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Flux Open Data actifs sans clé")
                        .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    Text("Les tracés, SNCF TER/TGV + voies en gare, Bordeaux, Toulouse, Nantes, Rennes, Montpellier, Nice, Lille et Marseille fonctionnent déjà via transport.data.gouv.fr. Ajoutez ci-dessous vos clés développeur (ex: CTS Strasbourg, Grand Lyon format user:mdp, SNCF Navitia) pour débloquer encore plus de flux temps réel.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(14)
        }
    }

    @ViewBuilder
    private func apiKeyCard(for identifier: FlowAPIKeyIdentifier) -> some View {
        let isConfigured = keyStore.hasKey(for: identifier)
        let binding = Binding<String>(
            get: { draftKeys[identifier] ?? "" },
            set: { draftKeys[identifier] = $0 }
        )

        AccountSectionGroup {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(identifier.title)
                            .font(.system(.subheadline, design: .rounded).weight(.semibold))
                        Text(identifier.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Text(isConfigured ? "Active" : "Optionnelle")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .foregroundStyle(isConfigured ? .green : .secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background((isConfigured ? Color.green : Color.secondary).opacity(0.14), in: Capsule())
                }

                HStack(spacing: 8) {
                    SecureField(
                        identifier == .tcl ? "identifiant:mot_de_passe" : "Coller la clé API...",
                        text: binding
                    )
                    .font(.system(.footnote, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    #if canImport(UIKit)
                    .textInputAutocapitalization(.never)
                    #endif

                    Button("Enregistrer") {
                        preferences.triggerHapticImpact()
                        keyStore.setKey(draftKeys[identifier] ?? "", for: identifier)
                        savedBadgeIdentifier = identifier
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                HStack {
                    if let url = URL(string: identifier.signupURLString) {
                        Link(destination: url) {
                            Label("Créer un compte développeur", systemImage: "arrow.up.right.square")
                                .font(.caption.weight(.semibold))
                        }
                    }

                    Spacer()

                    if savedBadgeIdentifier == identifier {
                        Text("Enregistrée")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.green)
                    }
                }
            }
            .padding(14)
        }
    }
}
