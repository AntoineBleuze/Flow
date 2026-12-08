import CoreLocation
import MapKit
#if canImport(UIKit)
import UIKit
#endif

final class StationPlatformPolygon: MKPolygon {
    var platformRef: String = ""
    var isHighlighted: Bool = false
}

final class StationPlatformPolyline: MKPolyline {
    var platformRef: String = ""
    var isHighlighted: Bool = false
}

final class StationPlatformBadgeAnnotation: NSObject, MKAnnotation {
    let coordinate: CLLocationCoordinate2D
    let title: String?
    let subtitle: String?
    let labelText: String
    let isHighlighted: Bool

    init(
        coordinate: CLLocationCoordinate2D,
        labelText: String,
        subtitle: String? = nil,
        isHighlighted: Bool
    ) {
        self.coordinate = coordinate
        self.title = labelText
        self.subtitle = subtitle
        self.labelText = labelText
        self.isHighlighted = isHighlighted
    }
}

#if canImport(UIKit)
final class StationPlatformBadgeAnnotationView: MKAnnotationView {
    private let pillView = UIView()
    private let label = UILabel()

    override init(annotation: MKAnnotation?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        setupUI()
    }

    required init?(coder aDecoder: NSCoder) {
        super.init(coder: aDecoder)
        setupUI()
    }

    private func setupUI() {
        canShowCallout = true
        pillView.layer.cornerRadius = 9
        pillView.layer.cornerCurve = .continuous
        pillView.layer.borderWidth = 1.5
        pillView.layer.shadowColor = UIColor.black.cgColor
        pillView.layer.shadowOpacity = 0.25
        pillView.layer.shadowRadius = 4
        pillView.layer.shadowOffset = CGSize(width: 0, height: 2)
        addSubview(pillView)

        label.font = UIFont.systemFont(ofSize: 11, weight: .heavy)
        label.textAlignment = .center
        pillView.addSubview(label)
    }

    func configure(with anno: StationPlatformBadgeAnnotation) {
        label.text = anno.labelText
        if anno.isHighlighted {
            pillView.backgroundColor = UIColor.systemBlue
            pillView.layer.borderColor = UIColor.white.cgColor
            label.textColor = .white
            zPriority = .max
            displayPriority = .required
        } else {
            pillView.backgroundColor = UIColor.secondarySystemBackground.withAlphaComponent(0.92)
            pillView.layer.borderColor = UIColor.systemGray3.cgColor
            label.textColor = .label
            zPriority = MKAnnotationViewZPriority(rawValue: 650)
            displayPriority = .defaultHigh
        }

        let textSize = label.intrinsicContentSize
        let width = max(24, textSize.width + 12)
        let height: CGFloat = 20
        frame = CGRect(x: 0, y: 0, width: width, height: height)
        pillView.frame = bounds
        label.frame = bounds
    }
}
#endif
