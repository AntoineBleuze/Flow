import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Feuille Liquid Glass dédiée à l'envoi d'un itinéraire planifié vers l'iPhone
/// via Apple Handoff, AirDrop / Messages (`ShareLink`), QR Code et lien `flow://`.
struct SendItineraryToPhoneSheet: View {
    let payload: PlannedItineraryPayload

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var didCopyLink = false

    private let ciContext = CIContext()

    private var deepLinkURL: URL? {
        payload.makeDeepLinkURL()
    }

    private var qrImage: Image? {
        guard let urlString = deepLinkURL?.absoluteString,
              let data = urlString.data(using: .utf8) else {
            return nil
        }

        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"

        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }

        #if canImport(AppKit)
        let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        return Image(nsImage: nsImage)
        #elseif canImport(UIKit)
        return Image(uiImage: UIImage(cgImage: cgImage))
        #else
        return nil
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            ScrollView {
                VStack(spacing: 16) {
                    summaryCard
                    handoffStatusCard
                    qrCodeCard
                    actionButtons
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .scrollContentBackground(.hidden)
        }
        .liquidGlassBackground()
        .onAppear {
            PlannedItineraryHandoffManager.shared.publishHandoff(for: payload)
        }
    }

    private var headerBar: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "iphone.and.arrow.forward")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.blue)
                Text("Envoyer sur iPhone")
                    .font(.system(size: 20, weight: .bold, design: .rounded))
            }

            Spacer()

            LiquidGlassCircleButton(icon: "xmark", size: 32, iconSize: 13, iconWeight: .bold) {
                dismiss()
            }
            .accessibilityLabel("Fermer")
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 10)
    }

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "circle.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(.blue)
                Text(payload.fromName ?? "Ma position actuelle")
                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    .lineLimit(1)
                Spacer()
                if let dep = payload.departureTimeLabel {
                    Text(dep)
                        .font(.system(.caption, design: .rounded).weight(.bold))
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Image(systemName: "mappin.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.green)
                Text(payload.toName)
                    .font(.system(.headline, design: .rounded).weight(.bold))
                    .lineLimit(1)
                Spacer()
                if let arr = payload.arrivalTimeLabel {
                    Text(arr)
                        .font(.system(.subheadline, design: .rounded).weight(.bold))
                        .foregroundStyle(.primary)
                }
            }

            HStack(spacing: 8) {
                if let duration = payload.durationMinutes {
                    Label("~\(duration) min", systemImage: "clock.fill")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                }

                if let date = payload.plannedDate {
                    let prefix = payload.isArrivalTime ? "Arrivée" : "Départ"
                    Text("• \(prefix) \(date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            if !payload.summaryLines.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(payload.summaryLines.enumerated()), id: \.offset) { _, lineCode in
                            Text(lineCode)
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.blue.opacity(0.14), in: Capsule())
                                .foregroundStyle(.blue)
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
        )
    }

    private var handoffStatusCard: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.blue.opacity(0.16))
                    .frame(width: 36, height: 36)
                Image(systemName: "laptopcomputer.and.iphone")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.blue)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Apple Handoff actif")
                    .font(.system(.subheadline, design: .rounded).weight(.bold))
                Text("Approchez votre iPhone (même compte Apple) et touchez l'icône Flow dans le sélecteur d'apps.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.blue.opacity(colorScheme == .dark ? 0.14 : 0.08))
        )
    }

    @ViewBuilder
    private var qrCodeCard: some View {
        if let qrImage {
            VStack(spacing: 10) {
                qrImage
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 156, height: 156)
                    .padding(12)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .shadow(color: .black.opacity(0.08), radius: 8, y: 3)

                Text("Scannez avec l'appareil photo de votre iPhone pour ouvrir le trajet directement dans Flow.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
            )
        }
    }

    private var actionButtons: some View {
        HStack(spacing: 10) {
            if let url = deepLinkURL {
                ShareLink(
                    item: url,
                    subject: Text("Itinéraire Flow vers \(payload.toName)"),
                    message: Text("Ouvre cet itinéraire dans Flow sur ton iPhone :")
                ) {
                    HStack(spacing: 6) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 14, weight: .semibold))
                        Text("AirDrop / Partager")
                            .font(.system(.subheadline, design: .rounded).weight(.bold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.blue, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Button {
                copyLinkToPasteboard()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: didCopyLink ? "checkmark.circle.fill" : "doc.on.doc")
                        .font(.system(size: 14, weight: .semibold))
                    Text(didCopyLink ? "Copié" : "Copier le lien")
                        .font(.system(.subheadline, design: .rounded).weight(.bold))
                }
                .foregroundStyle(didCopyLink ? .green : .primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            .buttonStyle(.liquidGlassInteractive)
        }
    }

    private func copyLinkToPasteboard() {
        guard let urlString = deepLinkURL?.absoluteString else { return }
        #if canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(urlString, forType: .string)
        #elseif canImport(UIKit)
        UIPasteboard.general.string = urlString
        #endif
        withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
            didCopyLink = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            withAnimation {
                didCopyLink = false
            }
        }
    }
}
