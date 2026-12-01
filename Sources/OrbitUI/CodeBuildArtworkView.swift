#if os(iOS)
import UIKit
import OrbitCore

@MainActor public final class CodeBuildArtworkView: UIView {
    private let faded = UIImageView()
    private let filled = UIImageView()
    private let fill = UIView()
    private let dial = UIView()
    private let revealed = UIImageView()
    private let wedge = CAShapeLayer()
    private var fillHeight: NSLayoutConstraint!
    private let placeholder: UIImage?
    private let artworkMode: UIView.ContentMode
    private var artwork: Data?
    private var jobID: String?
    private var fillFraction = 0.0
    private var installFraction: Double?
    private var finished = false

    public init(compact: Bool = false) {
        let dialSize: CGFloat = compact ? 35 : 56
        artworkMode = compact ? .scaleAspectFit : .scaleAspectFill
        placeholder = UIImage(systemName: "app.dashed", withConfiguration: compact ? nil : UIImage.SymbolConfiguration(pointSize: 60))
        super.init(frame: .zero)
        backgroundColor = compact ? .clear : .secondarySystemBackground
        isUserInteractionEnabled = false
        clipsToBounds = true
        layer.cornerRadius = compact ? 14 : 22
        layer.cornerCurve = .continuous
        isAccessibilityElement = true
        accessibilityTraits = [.image]
        accessibilityLabel = "App icon"
        accessibilityIdentifier = "CodeBuildArtwork"

        for image in [faded, filled, revealed] {
            image.tintColor = compact ? .tertiaryLabel : .secondaryLabel
            image.contentMode = .scaleAspectFit
            image.image = placeholder
        }
        fill.alpha = 0
        fill.clipsToBounds = true
        dial.alpha = 0
        dial.backgroundColor = UIColor.black.withAlphaComponent(0.08)
        dial.layer.cornerRadius = dialSize / 2
        dial.clipsToBounds = true

        // Reveal the artwork inside the dial as a stroke sweeps clockwise
        // from twelve o'clock. The stroke reaches the center of the circle.
        let reveal = UIView()
        let center = dialSize / 2
        let radius = center / 2
        wedge.frame = CGRect(x: 0, y: 0, width: dialSize, height: dialSize)
        wedge.path = UIBezierPath(arcCenter: CGPoint(x: center, y: center), radius: radius,
                                 startAngle: -.pi / 2, endAngle: 3 * .pi / 2, clockwise: true).cgPath
        wedge.fillColor = nil
        wedge.strokeColor = UIColor.white.cgColor
        wedge.lineWidth = radius * 2
        wedge.strokeEnd = 0
        reveal.layer.mask = wedge
        revealed.backgroundColor = backgroundColor
        for child in [faded, fill, filled, dial, reveal, revealed] { child.translatesAutoresizingMaskIntoConstraints = false }
        addSubview(faded)
        addSubview(fill)
        fill.addSubview(filled)
        addSubview(dial)
        dial.addSubview(reveal)
        reveal.addSubview(revealed)
        fillHeight = fill.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            faded.topAnchor.constraint(equalTo: topAnchor),
            faded.bottomAnchor.constraint(equalTo: bottomAnchor),
            faded.leadingAnchor.constraint(equalTo: leadingAnchor),
            faded.trailingAnchor.constraint(equalTo: trailingAnchor),
            fill.leadingAnchor.constraint(equalTo: leadingAnchor),
            fill.trailingAnchor.constraint(equalTo: trailingAnchor),
            fill.bottomAnchor.constraint(equalTo: bottomAnchor),
            fillHeight,
            filled.heightAnchor.constraint(equalTo: heightAnchor),
            filled.leadingAnchor.constraint(equalTo: fill.leadingAnchor),
            filled.trailingAnchor.constraint(equalTo: fill.trailingAnchor),
            filled.bottomAnchor.constraint(equalTo: fill.bottomAnchor),
            dial.centerXAnchor.constraint(equalTo: centerXAnchor),
            dial.centerYAnchor.constraint(equalTo: centerYAnchor),
            dial.widthAnchor.constraint(equalToConstant: dialSize),
            dial.heightAnchor.constraint(equalTo: dial.widthAnchor),
            reveal.topAnchor.constraint(equalTo: dial.topAnchor),
            reveal.bottomAnchor.constraint(equalTo: dial.bottomAnchor),
            reveal.leadingAnchor.constraint(equalTo: dial.leadingAnchor),
            reveal.trailingAnchor.constraint(equalTo: dial.trailingAnchor),
            revealed.widthAnchor.constraint(equalTo: widthAnchor),
            revealed.heightAnchor.constraint(equalTo: heightAnchor),
            revealed.centerXAnchor.constraint(equalTo: reveal.centerXAnchor),
            revealed.centerYAnchor.constraint(equalTo: reveal.centerYAnchor)
        ])
    }

    public required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public func setArtwork(_ png: Data?) {
        guard png != artwork else { return }
        artwork = png
        guard let png, let image = UIImage(data: png), image.size.width > 0, image.size.height > 0 else {
            for view in [faded, filled, revealed] {
                view.image = placeholder
                view.contentMode = .scaleAspectFit
            }
            return
        }
        let scale = min(1, 288 / max(image.size.width, image.size.height))
        let size = CGSize(width: max(1, image.size.width * scale), height: max(1, image.size.height * scale))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let bounds = CGRect(origin: .zero, size: size)
        let dimmed = UIGraphicsImageRenderer(size: size, format: format).image { context in
            image.draw(in: bounds)
            UIColor.black.withAlphaComponent(0.46).setFill()
            context.fill(bounds, blendMode: .sourceAtop)
        }
        faded.image = image
        filled.image = dimmed
        revealed.image = image
        for view in [faded, filled, revealed] { view.contentMode = artworkMode }
    }

    public override func layoutSubviews() {
        fillHeight.constant = bounds.height * fillFraction
        super.layoutSubviews()
    }

    public func update(job: CodeJob?, fraction: Double, animated: Bool) {
        let changedJob = jobID != job?.id
        if changedJob {
            jobID = job?.id
            fillFraction = 0
            installFraction = nil
            finished = false
            fillHeight.constant = 0
            for view in [dial, faded, fill] { view.layer.removeAllAnimations() }
            UIView.performWithoutAnimation {
                dial.alpha = 0
                faded.alpha = job == nil ? 1 : 0.12
                fill.alpha = job == nil ? 0 : 1
                layoutIfNeeded()
            }
            wedge.removeAnimation(forKey: "strokeEnd")
            setWedge(0, duration: 0)
            accessibilityValue = job == nil ? nil : "Building"
        }
        guard let job else { return }
        let succeeded = job.state == .succeeded
        let phase = installationProgress(for: job)
        let built = job.builtAt != nil || job.installHandoff != nil || phase != nil || succeeded
        // Newly discovered commands can expand the Live Activity's denominator.
        let nextFill = built ? 1 : max(fillFraction, fraction)
        let lastInstall = installFraction
        let enteringInstall = phase != nil && lastInstall == nil
        let finishingInstall = succeeded && lastInstall != nil
        guard nextFill != fillFraction || phase != lastInstall || succeeded != finished else { return }
        let fillChanged = nextFill != fillFraction
        fillFraction = nextFill
        installFraction = phase
        finished = succeeded
        accessibilityValue = succeeded ? "Complete" : phase != nil ? "Installing" : built ? "Build complete" : "Building"

        let duration = animated && !(succeeded && changedJob) ? 0.32 : 0
        if fillChanged {
            fillHeight.constant = bounds.height * nextFill
            UIView.animate(withDuration: duration, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.layoutIfNeeded()
            }
        }
        let dialDelay = enteringInstall && fillChanged ? duration : 0
        if enteringInstall { setWedge(0, duration: 0) }
        setWedge(finishingInstall ? 1 : phase ?? 0, duration: duration, delay: dialDelay)
        UIView.animate(withDuration: duration, delay: finishingInstall ? duration : dialDelay,
                       options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.dial.alpha = phase == nil ? 0 : 1
            self.faded.alpha = succeeded ? 1 : 0.12
            self.fill.alpha = succeeded ? 0 : 1
        }
    }

    /// CoreDevice reports stage boundaries and the final result.
    private func installationProgress(for job: CodeJob) -> Double? {
        guard job.state == .running else { return nil }
        if job.installation != nil { return 1 }
        if job.progressStage.hasPrefix("Checking installation") { return 2.0 / 3 }
        if job.progressStage.hasPrefix("Installing on your phone") || job.installHandoff?.acknowledged == true { return 1.0 / 3 }
        return nil
    }

    private func setWedge(_ fraction: Double, duration: TimeInterval, delay: TimeInterval = 0) {
        let target = CGFloat(fraction)
        guard wedge.strokeEnd != target else { return }
        let start = wedge.presentation()?.strokeEnd ?? wedge.strokeEnd
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        wedge.strokeEnd = target
        CATransaction.commit()
        wedge.removeAnimation(forKey: "strokeEnd")
        guard duration > 0 else { return }
        let animation = CABasicAnimation(keyPath: "strokeEnd")
        animation.fromValue = start
        animation.toValue = target
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        if delay > 0 {
            animation.beginTime = wedge.convertTime(CACurrentMediaTime(), from: nil) + delay
            animation.fillMode = .backwards
        }
        wedge.add(animation, forKey: "strokeEnd")
    }
}
#endif
