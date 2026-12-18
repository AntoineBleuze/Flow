import SwiftUI

#if canImport(UIKit)
    import UIKit
#endif

struct LineIcon: View {
    let type: TransportType
    let lineId: String
    let size: CGFloat
    let customColor: Color?
    let customTextColor: Color?
    let cityId: FlowCityId

    // Init depuis un objet TransportLine complet
    init(line: TransportLine, size: CGFloat = 30, cityId: FlowCityId? = nil) {
        let resolvedCity = cityId ?? line.cityId
        self.type = line.type
        self.lineId = line.lineId
        self.size = size
        self.cityId = resolvedCity
        if let hex = line.colorHex, !hex.isEmpty {
            self.customColor = Color(hex: hex)
            if let textHex = line.textColorHex, !textHex.isEmpty {
                self.customTextColor = Color(hex: textHex)
            } else {
                self.customTextColor = Color(hex: CityCharter.defaultContrastHex(forHex: hex))
            }
        } else {
            let resolved = CityCharter.resolveColors(name: line.lineId, type: line.type, city: resolvedCity)
            self.customColor = resolved.bg
            self.customTextColor = resolved.text
        }
    }

    // Init manuel
    init(
        type: TransportType,
        lineId: String,
        size: CGFloat = 30,
        customColor: Color? = nil,
        cityId: FlowCityId? = nil
    ) {
        let resolvedCity = cityId ?? MapDataService.shared.currentActiveCityCode
        self.type = type
        self.lineId = lineId
        self.size = size
        self.cityId = resolvedCity
        if let customColor {
            self.customColor = customColor
            self.customTextColor = nil
        } else {
            let resolved = CityCharter.resolveColors(name: lineId, type: type, city: resolvedCity)
            self.customColor = resolved.bg
            self.customTextColor = resolved.text
        }
    }

    private func opticalOffset(for text: String, size: CGFloat) -> (x: CGFloat, y: CGFloat) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        var offsetX: CGFloat = 0
        var offsetY: CGFloat = -size * 0.022

        switch clean {
        case "C":
            offsetX = size * 0.022
            offsetY = -size * 0.020
        case "E", "F", "K", "L":
            offsetX = size * 0.012
            offsetY = -size * 0.022
        case "J":
            offsetX = -size * 0.015
            offsetY = -size * 0.022
        case "A":
            offsetX = 0
            offsetY = -size * 0.028
        case "T", "Y":
            offsetX = 0
            offsetY = size * 0.005
        default:
            break
        }
        return (offsetX, offsetY)
    }

    var body: some View {
        if let asset = CityCharter.resolvedSVGAssetName(lineId: lineId, type: type, city: cityId, preferSquare: true) {
            Image(asset)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
        } else {
            let resolved = CityCharter.resolveColors(name: lineId, type: type, city: cityId)
            let effectiveBg = customColor ?? resolved.bg
            let textColor = customTextColor ?? resolved.text
            let displayText = CityCharter.displayLabel(lineId: lineId, type: type, city: cityId)
            let shape = CityCharter.badgeShape(lineId: lineId, type: type, city: cityId)
            let isNational = CityCharter.isNationalRailBrand(lineId)

            switch shape {
            case .circle:
                let isBis = displayText.uppercased().contains("BIS")
                let fontSize = isBis ? size * 0.36 : (displayText.count > 1 ? size * 0.46 : size * 0.56)
                let offset = opticalOffset(for: displayText, size: size)
                ZStack {
                    Circle().fill(effectiveBg)
                    Text(displayText)
                        .font(.system(size: fontSize, weight: .bold, design: .default))
                        .foregroundColor(textColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .offset(x: offset.x, y: offset.y)
                }
                .frame(width: size, height: size)

            case .tramStripes:
                let cornerRadius = size * 0.18
                let barHeight = max(2.0, size * 0.14)
                let fontSize = displayText.count > 3 ? size * 0.36 : (displayText.count > 2 ? size * 0.40 : size * 0.46)
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color.white)
                    VStack(spacing: 0) {
                        RoundedRectangle(cornerRadius: size * 0.08, style: .continuous)
                            .fill(effectiveBg)
                            .frame(height: barHeight)
                            .padding(.horizontal, 1.5)
                            .padding(.top, 1.5)
                        Spacer(minLength: 0)
                        RoundedRectangle(cornerRadius: size * 0.08, style: .continuous)
                            .fill(effectiveBg)
                            .frame(height: barHeight)
                            .padding(.horizontal, 1.5)
                            .padding(.bottom, 1.5)
                    }
                    Text(displayText)
                        .font(.system(size: fontSize, weight: .bold, design: .default))
                        .foregroundColor(Color(red: 0.145, green: 0.188, blue: 0.231))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .offset(y: -size * 0.01)
                }
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))

            case .batobus:
                let width = max(size * 1.25, CGFloat(displayText.count) * size * 0.36 + size * 0.55)
                ZStack {
                    Capsule(style: .continuous)
                        .fill(effectiveBg)
                        .overlay(
                            Capsule(style: .continuous)
                                .stroke(Color.white.opacity(0.65), lineWidth: max(1.0, size * 0.04))
                        )
                    HStack(spacing: max(2.0, size * 0.06)) {
                        Image(systemName: "ferry.fill")
                            .font(.system(size: size * 0.30, weight: .bold))
                        Text(displayText)
                            .font(.system(size: size * 0.42, weight: .bold, design: .default))
                    }
                    .foregroundColor(textColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .padding(.horizontal, 4)
                }
                .frame(width: width, height: size)

            case .capsule:
                let isLong = displayText.count > 2
                let width = isLong ? max(size * 1.2, CGFloat(displayText.count) * size * 0.36 + size * 0.36) : size
                ZStack {
                    Capsule(style: .continuous)
                        .fill(effectiveBg)
                    Text(displayText)
                        .font(.system(size: isLong ? size * 0.38 : size * 0.48, weight: .bold, design: .default))
                        .foregroundColor(textColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.45)
                        .padding(.horizontal, isLong ? 5 : 2)
                }
                .frame(width: width, height: size)

            case .roundedSquare(let cornerRatio):
                let cornerRadius = size * cornerRatio
                let offset = opticalOffset(for: displayText, size: size)
                let isLong = displayText.count > 2 || isNational
                let useIDFFont = CityCharter.usesIDFVoyageurFont(type: type, city: cityId)
                let fontSize = isLong ? size * 0.36 : (displayText.count > 1 ? size * 0.46 : size * 0.56)
                let width = isLong ? max(size * 1.25, CGFloat(displayText.count) * size * 0.34 + size * 0.35) : size
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(effectiveBg)
                    Text(displayText)
                        .font(useIDFFont
                            ? .custom("IDFVoyageur-Medium", size: fontSize)
                            : .system(size: fontSize, weight: .bold, design: .default))
                        .foregroundColor(textColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.45)
                        .padding(.horizontal, isLong ? 4 : 0)
                        .offset(x: offset.x, y: offset.y)
                }
                .frame(width: width, height: size)
            }
        }
    }
}
