#if os(iOS)
import UIKit
import OrbitCore

@MainActor final class CodeLogController: UIViewController {
    private let appTitle = UILabel()
    private let actionTitle = UILabel()
    private let text = UITextView()
    private let icon = CodeBuildArtworkView()
    private let progress = UIProgressView(progressViewStyle: .default)
    private let status = CodeBuildFittingLabel(style: .subheadline)
    private let work = CodeBuildFittingLabel(style: .footnote)
    private let notice = CodeBuildSwitchNotice()
    private let detail = UILabel()
    private let console = UIButton(type: .system)
    private let summaryScroll = UIScrollView()
    private weak var monitor: CodeBuildMonitor?
    private var job: CodeJob
    private var showConsole: Bool
    private let xcodeRecovery: ((UIViewController, CodeXcodeCompatibility) -> Void)?
    var jobID: String { job.id }

    init(job: CodeJob, showConsole: Bool = false, monitor: CodeBuildMonitor, iconPNG: Data? = nil,
         xcodeRecovery: ((UIViewController, CodeXcodeCompatibility) -> Void)? = nil) {
        self.monitor = monitor
        self.job = job
        self.showConsole = showConsole
        self.xcodeRecovery = xcodeRecovery
        super.init(nibName: nil, bundle: nil)
        icon.setArtwork(iconPNG)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        configureHeading()
        configureSummary()
        configureConsole()
        NotificationCenter.default.addObserver(self, selector: #selector(buildChanged), name: CodeBuildMonitor.changed, object: monitor)
        update(monitor?.job?.id == job.id ? monitor?.job : job)
    }

    private func configureHeading() {
        navigationItem.largeTitleDisplayMode = .never
        appTitle.font = UIFontMetrics(forTextStyle: .headline).scaledFont(for: .systemFont(ofSize: 17, weight: .semibold), maximumPointSize: 20)
        actionTitle.font = UIFontMetrics(forTextStyle: .caption2).scaledFont(for: .systemFont(ofSize: 11), maximumPointSize: 13)
        actionTitle.textColor = .secondaryLabel
        for label in [appTitle, actionTitle] {
            label.textAlignment = .center
            label.lineBreakMode = .byTruncatingTail
            label.adjustsFontForContentSizeCategory = true
        }
        appTitle.accessibilityIdentifier = "CodeBuildAppTitle"
        actionTitle.accessibilityIdentifier = "CodeBuildActionTitle"
        let heading = UIStackView(arrangedSubviews: [actionTitle, appTitle])
        heading.axis = .vertical
        heading.spacing = 2
        heading.widthAnchor.constraint(lessThanOrEqualToConstant: 220).isActive = true
        navigationItem.titleView = heading
        navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
    }

    private func configureSummary() {
        progress.isAccessibilityElement = true
        progress.accessibilityLabel = "Build progress"
        progress.accessibilityIdentifier = "CodeBuildProgress"
        progress.accessibilityTraits = [.updatesFrequently]
        status.textAlignment = .center
        status.textColor = .secondaryLabel
        status.accessibilityIdentifier = "CodeBuildStage"
        work.textColor = .secondaryLabel
        work.textAlignment = .center
        work.accessibilityIdentifier = "CodeBuildWork"
        detail.font = .preferredFont(forTextStyle: .footnote)
        detail.textColor = .secondaryLabel
        detail.textAlignment = .center
        detail.numberOfLines = 0
        detail.adjustsFontForContentSizeCategory = true
        detail.accessibilityIdentifier = "CodeBuildStatus"

        let artwork = UIView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        artwork.addSubview(icon)
        let summary = UIStackView(arrangedSubviews: [artwork, progress, status, work, notice])
        summary.axis = .vertical
        summary.setCustomSpacing(20, after: artwork)
        summary.setCustomSpacing(12, after: progress)
        summary.setCustomSpacing(16, after: work)
        for child in [summaryScroll, summary, detail] { child.translatesAutoresizingMaskIntoConstraints = false }
        view.addSubview(summaryScroll)
        summaryScroll.addSubview(summary)
        summaryScroll.addSubview(detail)

        // Center the fixed progress controls independently of extra diagnostics.
        let content = summaryScroll.contentLayoutGuide
        let frame = summaryScroll.frameLayoutGuide
        let summaryArea = UILayoutGuide()
        summaryScroll.addLayoutGuide(summaryArea)
        let fitHeight = summaryArea.heightAnchor.constraint(equalTo: frame.heightAnchor)
        fitHeight.priority = .defaultHigh
        let fitWidth = summary.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -48)
        fitWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            summaryScroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            summaryScroll.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            summaryScroll.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            content.widthAnchor.constraint(equalTo: frame.widthAnchor),
            summaryArea.topAnchor.constraint(equalTo: content.topAnchor),
            summaryArea.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor),
            summaryArea.heightAnchor.constraint(greaterThanOrEqualTo: frame.heightAnchor),
            fitHeight,
            summary.centerYAnchor.constraint(equalTo: summaryArea.centerYAnchor),
            summary.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            summary.topAnchor.constraint(greaterThanOrEqualTo: summaryArea.topAnchor, constant: 16),
            summary.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: -48),
            summary.widthAnchor.constraint(lessThanOrEqualToConstant: 346),
            fitWidth,
            icon.centerXAnchor.constraint(equalTo: artwork.centerXAnchor),
            icon.topAnchor.constraint(equalTo: artwork.topAnchor),
            icon.bottomAnchor.constraint(equalTo: artwork.bottomAnchor),
            icon.widthAnchor.constraint(equalToConstant: 96),
            icon.heightAnchor.constraint(equalTo: icon.widthAnchor),
            status.heightAnchor.constraint(equalToConstant: 72),
            work.heightAnchor.constraint(equalToConstant: 28),
            notice.heightAnchor.constraint(equalToConstant: 56),
            detail.topAnchor.constraint(equalTo: summary.bottomAnchor, constant: 12),
            detail.leadingAnchor.constraint(equalTo: summary.leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: summary.trailingAnchor),
            detail.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -16)
        ])
        let fitContent = content.heightAnchor.constraint(equalTo: summaryArea.heightAnchor)
        fitContent.priority = .defaultLow
        fitContent.isActive = true
    }

    private func configureConsole() {
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.isEditable = false
        text.accessibilityIdentifier = "CodeBuildConsole"
        text.translatesAutoresizingMaskIntoConstraints = false
        console.translatesAutoresizingMaskIntoConstraints = false
        console.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.showConsole.toggle()
            self.update(self.job)
        }, for: .touchUpInside)
        view.addSubview(text)
        view.addSubview(console)
        NSLayoutConstraint.activate([
            summaryScroll.bottomAnchor.constraint(equalTo: console.topAnchor, constant: -12),
            console.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
            console.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            text.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            text.bottomAnchor.constraint(equalTo: summaryScroll.bottomAnchor),
            text.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            text.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor)
        ])
    }

    @objc private func buildChanged() {
        guard let monitor, monitor.job?.id == job.id else { return }
        update(monitor.job)
    }

    func update(_ snapshot: CodeJob?) {
        guard let snapshot else { return }
        let value = monitor?.job?.id == snapshot.id ? monitor?.job ?? snapshot : snapshot
        job = value
        guard isViewLoaded else { return }
        if let separator = value.title.range(of: " · ") {
            title = String(value.title[separator.upperBound...])
            actionTitle.text = String(value.title[..<separator.lowerBound])
        } else {
            // Some older status replies omit the name from the accepted job title.
            if actionTitle.text == nil { title = value.title }
        }
        appTitle.text = title
        actionTitle.isHidden = actionTitle.text == nil
        text.isHidden = !showConsole
        summaryScroll.isHidden = showConsole
        let log = value.log.isEmpty ? "Starting on your Mac…" : value.log
        let source = value.deviceBuildSourceSummary
        let output = source.map { log.hasPrefix($0) ? log : $0 + "\n\n" + log } ?? log
        if text.text != output { text.text = output }
        console.setTitle(showConsole ? "Hide Console" : "Show Console", for: .normal)

        let animated = view.window != nil && !UIAccessibility.isReduceMotionEnabled
        let fraction = monitor?.fraction(for: value) ?? CodeBuildActivityProgress(value).fraction(for: value)
        if progress.progress != Float(fraction) { progress.setProgress(Float(fraction), animated: animated) }
        progress.accessibilityValue = value.progressSummary
        progress.alpha = value.state == .failed || value.state == .cancelled ? 0.35 : 1
        if let png = value.appIcon?.png { icon.setArtwork(png) }
        icon.update(job: value, fraction: fraction, animated: animated)
        work.show(value.state == .running || value.state == .succeeded ? value.progressSummary : nil)
        notice.update(canSwitch: monitor?.canSwitchApps(for: value) ?? true, visible: value.state == .running, animated: animated)

        if let issue = value.xcodeCompatibility, let xcodeRecovery {
            if navigationItem.leftBarButtonItem == nil {
                navigationItem.leftBarButtonItem = UIBarButtonItem(title: "Update Xcode", primaryAction: UIAction { [weak self] _ in
                    guard let self else { return }
                    xcodeRecovery(self, issue)
                })
            }
        } else { navigationItem.leftBarButtonItem = nil }
        var message = value.failureMessage
        switch value.state {
        case .running:
            status.show(value.installHandoff == nil ? value.progressStage : "Build Complete — Updating Orbit")
            if message == nil { message = monitor?.connectionNotice(for: value) }
        case .succeeded: status.show("Build Completed")
        case .failed:
            status.show("Build Failed")
            if message == nil { message = "Your Mac couldn’t complete this job. Open the console for details." }
        case .cancelled: status.show("Build Cancelled")
        }
        if value.xcodeCompatibility != nil { status.show("Xcode Update Needed") }
        detail.text = [source, message].compactMap { $0 }.joined(separator: "\n\n")
        detail.isHidden = detail.text?.isEmpty != false
    }
}

/// Fit changing text into the space reserved by the sheet.
@MainActor private final class CodeBuildFittingLabel: UILabel {
    private let style: UIFont.TextStyle

    init(style: UIFont.TextStyle) {
        self.style = style
        super.init(frame: .zero)
        numberOfLines = 0
        lineBreakMode = .byWordWrapping
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (label: CodeBuildFittingLabel, _) in
            label.setNeedsLayout()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ content: String?) {
        guard text != content else { return }
        text = content
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let preferred = UIFont.preferredFont(forTextStyle: style, compatibleWith: traitCollection)
        guard let text, bounds.width > 0 else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = lineBreakMode
        let size = bounds.size
        for points in stride(from: min(preferred.pointSize, 28), through: 6, by: -1) {
            let candidate = preferred.withSize(points)
            let needed = (text as NSString).boundingRect(with: CGSize(width: size.width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: candidate, .paragraphStyle: style], context: nil)
            if ceil(needed.height) <= size.height || points < 7 {
                if font != candidate { font = candidate }
                break
            }
        }
    }
}

@MainActor private final class CodeBuildSwitchNotice: UIView {
    private let symbol = UIImageView()
    private let message = CodeBuildFittingLabel(style: .footnote)
    private var canSwitch: Bool?

    init() {
        super.init(frame: .zero)
        layer.cornerRadius = 14
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        let row = UIStackView(arrangedSubviews: [symbol, message])
        row.alignment = .center
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        symbol.contentMode = .scaleAspectFit
        message.accessibilityIdentifier = "CodeBuildSwitchNotice"
        NSLayoutConstraint.activate([
            symbol.widthAnchor.constraint(equalToConstant: 20),
            symbol.heightAnchor.constraint(equalTo: symbol.widthAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
            message.heightAnchor.constraint(equalTo: row.heightAnchor)
        ])
        registerForTraitChanges(UITraitCollection.systemTraitsAffectingColorAppearance) { (notice: CodeBuildSwitchNotice, _) in
            notice.applyColor()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(canSwitch: Bool, visible: Bool, animated: Bool) {
        alpha = visible ? 1 : 0
        accessibilityElementsHidden = !visible
        guard self.canSwitch != canSwitch else { return }
        let shouldAnimate = animated && self.canSwitch != nil && visible
        self.canSwitch = canSwitch
        let apply = {
            self.symbol.image = UIImage(systemName: canSwitch ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
            self.message.show(canSwitch ? "You can switch to another app while Orbit is working" : "Do not leave Orbit yet!")
            self.applyColor()
        }
        if shouldAnimate {
            UIView.transition(with: self, duration: 0.28, options: [.transitionCrossDissolve, .beginFromCurrentState], animations: apply)
        } else {
            apply()
        }
    }

    private func applyColor() {
        let color: UIColor = canSwitch == true ? .systemGreen : .systemRed
        symbol.tintColor = color
        backgroundColor = color.withAlphaComponent(0.06)
        layer.borderColor = color.resolvedColor(with: traitCollection).withAlphaComponent(0.32).cgColor
    }
}
#endif
