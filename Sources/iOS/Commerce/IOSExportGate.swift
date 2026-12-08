import Foundation
import Observation
import VocelloiOSPolicies
// The gate's decision logic is Foundation-only so the macOS logic-test bundle
// compiles and runs it (PA-19); the presentation below is iPhone UI.
#if canImport(UIKit)
import SwiftUI
import UIKit
#endif

/// Owns a single, immutable export selection. Purchase completion never
/// silently exports anything without user action; when opened from a take,
/// the unlocked sheet offers an explicit one-tap Export Now button that
/// re-verifies access through this gate.
@MainActor @Observable
final class IOSExportGate {
    struct Presentation: Identifiable {
        let id = UUID()
        let urls: [URL]? // nil presents the purchase sheet, not an activity sheet.
        let pendingExport: (@MainActor () -> Void)?

        init(urls: [URL]?, pendingExport: (@MainActor () -> Void)? = nil) {
            self.urls = urls
            self.pendingExport = pendingExport
        }
    }
    var presentation: Presentation?
    private var requestID = UUID()
    private let commerce: @MainActor () -> IOSExportPurchaseState

    /// `commerce` is a test seam (PA-19); the app always consults the one
    /// StoreKit owner, `IOSExportCommerce.shared`.
    init(commerce: @escaping @MainActor () -> IOSExportPurchaseState = { IOSExportCommerce.shared }) {
        self.commerce = commerce
    }

    func share(urls: [URL], provenance: [IOSExportProvenance]) {
        guard !urls.isEmpty, urls.count == provenance.count else { return }
        perform(provenance: provenance) { [weak self] in
            self?.presentation = Presentation(urls: urls)
        }
    }

    func perform(provenance: [IOSExportProvenance], action: @escaping @MainActor () -> Void) {
        guard !provenance.isEmpty else { return }
        let id = UUID()
        requestID = id
        if IOSExportAccessPolicy.permits(provenance, unlocked: false) {
            action()
            return
        }
        let commerce = self.commerce
        Task { [weak self] in
            let store = commerce()
            await store.refresh()
            guard let self, self.requestID == id else { return }
            if store.permits(provenance) {
                action()
            } else {
                self.presentation = Presentation(urls: nil, pendingExport: { [weak self] in
                    self?.perform(provenance: provenance, action: action)
                })
            }
        }
    }
}

#if canImport(UIKit)
extension View {
    func iosExportPresentation(_ gate: IOSExportGate) -> some View {
        modifier(IOSExportPresentationModifier(gate: gate))
    }
}

private struct IOSExportPresentationModifier: ViewModifier {
    @Bindable var gate: IOSExportGate
    @State private var queuedExportAfterDismiss: (@MainActor () -> Void)?

    func body(content: Content) -> some View {
        content.sheet(
            item: $gate.presentation,
            onDismiss: {
                guard let pending = queuedExportAfterDismiss else { return }
                queuedExportAfterDismiss = nil
                pending()
            }
        ) { presentation in
            if let urls = presentation.urls {
                IOSExportActivitySheet(urls: urls)
            } else {
                IOSExportPurchaseSheet(
                    onExportNow: presentation.pendingExport.map { pending in
                        {
                            queuedExportAfterDismiss = pending
                            gate.presentation = nil
                        }
                    }
                )
            }
        }
    }
}

private struct IOSExportActivitySheet: UIViewControllerRepresentable {
    let urls: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: urls, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// The export unlock. It speaks onboarding's welcome language (the warm mode
/// backdrop, a gradient hero tile, a large title, benefit rows and the shared
/// glass CTA), so the app's one purchase looks like the rest of the app. The
/// actions pin to the bottom; at accessibility text sizes they scroll with the
/// content instead of covering it.
struct IOSExportPurchaseSheet: View {
    var onExportNow: (() -> Void)? = nil

    private let store = IOSExportCommerce.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var hasAttemptedProductLoad = false

    private static let privacyURL = URL(string: "https://vocello.vercel.app/privacy/")!
    private static let termsURL = URL(string: "https://vocello.vercel.app/terms/")!
    private static let supportURL = URL(string: "https://vocello.vercel.app/support/")!

    private var text: VocelloPresentationText { IOSAppLanguage.shared.presentation }
    private var isBusy: Bool {
        IOSExportPurchaseSheetPolicy.isBusy(
            access: store.access,
            operation: store.operation,
            hasAttemptedProductLoad: hasAttemptedProductLoad
        )
    }
    private var isShowingProductLoadingPlaceholder: Bool {
        store.access != .unlocked && store.product == nil && isBusy
    }
    private var busyLabel: String {
        switch store.operation {
        case .purchasing: return text.exportPurchasing
        case .restoring: return text.exportRestoring
        case .loading, .idle: return text.exportChecking
        }
    }
    private var pinsActions: Bool { !dynamicTypeSize.isAccessibilitySize }

    var body: some View {
        ZStack {
            IOSModeBackdrop(tint: Theme.Brand.gold, intensity: .warm)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                IOSScrollView(bottomFadeHeight: 0) {
                    VStack(spacing: 0) {
                        hero
                        benefits
                            .padding(.top, Theme.Spacing.xl)
                        if !pinsActions {
                            actions
                                .padding(.top, Theme.Spacing.xl)
                        }
                        footer
                            .padding(.top, Theme.Spacing.xl)
                    }
                    .padding(.horizontal, Theme.Spacing.xxl)
                    .padding(.bottom, Theme.Spacing.lg)
                }
                if pinsActions {
                    actions
                        .padding(.horizontal, Theme.Spacing.xxl)
                        .padding(.top, Theme.Spacing.md)
                        .padding(.bottom, Theme.Spacing.sm)
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationCornerRadius(28)
        .presentationBackground(Theme.Surface.canvas)
        .iosAppAnimation(Theme.Motion.easeOut, value: store.access)
        .iosAppAnimation(Theme.Motion.stateChange, value: store.notice)
        .task {
            await store.refresh()
            await store.loadProduct()
            hasAttemptedProductLoad = true
        }
        // A12-04: a purchase or restore outcome appears below the buttons,
        // away from VoiceOver focus; say it once when it changes.
        .onChange(of: store.notice) { _, notice in
            guard let notice else { return }
            StudioGenerationAnnouncer.post(
                IOSAppLanguage.shared.presentation.exportPurchaseNotice(notice, access: store.access)
            )
        }
    }

    // MARK: - Header

    private var topBar: some View {
        HStack {
            Spacer()
            Button {
                dismiss()
            } label: {
                IOSPlayerIconButtonChrome(symbol: "xmark", size: 36, symbolSize: 14)
                    .frame(width: Theme.HitTarget.minimum, height: Theme.HitTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(text.exportClose)
            .accessibilityIdentifier("exportPurchase_close")
        }
        .padding(.horizontal, Theme.Spacing.md)
        .padding(.top, Theme.Spacing.md)
    }

    private var hero: some View {
        VStack(spacing: 0) {
            IOSExportEmblem(isUnlocked: store.access == .unlocked)
                .accessibilityHidden(true)
                .padding(.bottom, Theme.Spacing.lg)

            Text(text.exportUnlockTitle)
                .iosScaledFont(size: 30, weight: .bold, relativeTo: .largeTitle)
                .tracking(-0.6)
                .foregroundStyle(Theme.Text.primary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            Text(text.exportBenefit)
                .iosScaledFont(size: 17, relativeTo: .body)
                .foregroundStyle(Theme.Text.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 320)
                .padding(.top, Theme.Spacing.snug)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, Theme.Spacing.sm)
    }

    private var benefits: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            IOSOnboardingBenefitRow(symbol: "checkmark", title: text.exportFreeDetail, detail: nil)
            IOSOnboardingBenefitRow(symbol: "infinity", title: text.exportOneTime, detail: nil)
        }
        // The fixed column widens to the page at accessibility sizes, as in onboarding.
        .frame(width: pinsActions ? 300 : nil, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Actions

    private var actions: some View {
        VStack(spacing: Theme.Spacing.sm) {
            if store.access == .unlocked {
                unlockedCard
            } else if let product = store.product {
                IOSPrimaryCTAButton(
                    title: text.exportBuy(product.displayPrice),
                    symbol: "lock.open.fill",
                    tint: Theme.Brand.gold,
                    isEnabled: !isBusy
                ) {
                    IOSHaptics.impact(.medium)
                    Task { await store.purchase() }
                }
                // The lock glyph is decoration; VoiceOver hears only the title and price.
                .accessibilityLabel(text.exportBuy(product.displayPrice))
                .accessibilityIdentifier("exportPurchase_buy")
            } else if isShowingProductLoadingPlaceholder {
                loadingProductBar
            } else {
                unavailable
            }
            if isBusy && !isShowingProductLoadingPlaceholder {
                HStack(spacing: Theme.Spacing.sm) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Theme.Text.secondary)
                    Text(busyLabel)
                        .font(.subheadline)
                        .foregroundStyle(Theme.Text.secondary)
                }
                .padding(.top, Theme.Spacing.xs)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("exportPurchase_progress")
            }
            // The unavailable branch already says this sentence; say it once.
            if let notice = store.notice,
               !(notice == .unavailable && store.access != .unlocked && store.product == nil) {
                Text(text.exportPurchaseNotice(notice, access: store.access))
                    .font(.subheadline)
                    .foregroundStyle(Theme.Text.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, Theme.Spacing.xs)
                    .accessibilityIdentifier("exportPurchase_status")
            }
            Button {
                Task { await store.restore() }
            } label: {
                Text(text.exportRestore)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.Brand.gold)
                    .frame(maxWidth: .infinity, minHeight: Theme.HitTarget.minimum)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(store.operation != .idle)
            .opacity(store.operation != .idle ? Theme.Opacity.disabled : 1)
            .accessibilityIdentifier("exportPurchase_restore")
        }
    }

    private var loadingProductBar: some View {
        HStack(spacing: Theme.Spacing.sm) {
            ProgressView()
                .controlSize(.small)
                .tint(Theme.Text.secondary)
            Text(busyLabel)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Theme.Text.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 56)
        .background {
            Capsule(style: .continuous)
                .fill(Color.white.opacity(0.05))
        }
        .overlay {
            Capsule(style: .continuous)
                .stroke(Color.white.opacity(0.10), lineWidth: 0.5)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("exportPurchase_progress")
    }

    private var unlockedCard: some View {
        VStack(spacing: Theme.Spacing.md) {
            VStack(spacing: Theme.Spacing.xs) {
                Label {
                    Text(text.exportUnlocked)
                        .foregroundStyle(Theme.Text.primary)
                } icon: {
                    Image(systemName: "checkmark.seal.fill")
                        .foregroundStyle(Theme.Brand.gold)
                }
                .font(.headline)
                .accessibilityIdentifier("exportPurchase_unlocked")

                Text(onExportNow != nil ? text.exportReadyToExport : text.exportUnlockedSettingsDetail)
                    .font(.subheadline)
                    .foregroundStyle(Theme.Text.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let onExportNow {
                IOSPrimaryCTAButton(
                    title: text.exportNow,
                    symbol: "square.and.arrow.up",
                    tint: Theme.Brand.gold,
                    isEnabled: !isBusy
                ) {
                    IOSHaptics.impact(.medium)
                    onExportNow()
                }
                .accessibilityLabel(text.exportNow)
                .accessibilityIdentifier("exportPurchase_exportNow")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(Theme.Spacing.lg)
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .fill(Theme.accentSurface(Theme.Brand.gold))
        }
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .stroke(Theme.accentStroke(Theme.Brand.gold), lineWidth: Theme.Stroke.hairline)
        }
    }

    private var unavailable: some View {
        VStack(spacing: Theme.Spacing.md) {
            Text(text.exportProductUnavailable)
                .font(.subheadline)
                .foregroundStyle(Theme.Text.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                Task {
                    await store.loadProduct()
                    hasAttemptedProductLoad = true
                }
            } label: {
                Text(text.exportReloadProduct)
                    .font(.headline)
                    .foregroundStyle(Theme.Text.primary)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .iosGatedGlass(tint: Theme.glassTint(), in: Capsule(), interactive: true, gatedFill: Theme.Surface.panel)
            .disabled(store.operation != .idle)
            .opacity(store.operation != .idle ? Theme.Opacity.disabled : 1)
            .accessibilityIdentifier("exportPurchase_reload")
        }
    }

    // MARK: - Footer

    private var footer: some View {
        VStack(spacing: Theme.Spacing.xs) {
            IOSExportFooterLinksLayout(horizontalSpacing: Theme.Spacing.sm, verticalSpacing: 0) {
                privacyLink
                linkSeparator
                termsLink
                linkSeparator
                supportLink
            }
            Text(text.exportThanks)
                .font(.footnote)
                .foregroundStyle(Theme.Text.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity)
    }

    private var linkSeparator: some View {
        Circle()
            .fill(Theme.Text.tertiary)
            .frame(idealWidth: 3, maxWidth: 3, idealHeight: 3, maxHeight: 3)
            .accessibilityHidden(true)
            .layoutValue(key: IOSExportFooterLinksSeparatorKey.self, value: true)
    }

    private var privacyLink: some View {
        footerLink(text.exportPrivacy, destination: Self.privacyURL)
            .accessibilityIdentifier("exportPurchase_privacy")
    }

    private var termsLink: some View {
        footerLink(text.exportTerms, destination: Self.termsURL)
            .accessibilityIdentifier("exportPurchase_terms")
    }

    private var supportLink: some View {
        footerLink(text.exportSupport, destination: Self.supportURL)
            .accessibilityIdentifier("exportPurchase_support")
    }

    /// The 44 pt frame and content shape live inside the label, so the whole
    /// target opens the link, not only the caption's words.
    private func footerLink(_ title: String, destination: URL) -> some View {
        Link(destination: destination) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.Text.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: Theme.HitTarget.minimum)
                .contentShape(Rectangle())
        }
    }
}

private struct IOSExportFooterLinksSeparatorKey: LayoutValueKey {
    static let defaultValue = false
}

/// Lays out the footer links in one centered row when all links and separators
/// fit the proposed width, and stacks the links vertically otherwise. Unlike
/// `ViewThatFits`, every link keeps one stable SwiftUI identity across Dynamic
/// Type sweeps so `XCUIAccessibilityAudit` tracks each link cleanly while long
/// localized strings (e.g. German, French) still stack at standard sizes.
private struct IOSExportFooterLinksLayout: Layout {
    var horizontalSpacing: CGFloat
    var verticalSpacing: CGFloat

    private func fitsHorizontally(_ subviews: Subviews, width: CGFloat) -> Bool {
        guard width.isFinite else { return true }
        let total = subviews.reduce(CGFloat(0)) { $0 + $1.sizeThatFits(.unspecified).width }
            + horizontalSpacing * CGFloat(max(0, subviews.count - 1))
        return total <= width
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        if fitsHorizontally(subviews, width: maxWidth) {
            let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
            let width = sizes.reduce(CGFloat(0)) { $0 + $1.width }
                + horizontalSpacing * CGFloat(max(0, sizes.count - 1))
            let height = sizes.map(\.height).max() ?? 0
            return CGSize(width: min(width, maxWidth), height: height)
        }
        let linkProposal = ProposedViewSize(width: proposal.width, height: nil)
        let links = subviews.filter { !$0[IOSExportFooterLinksSeparatorKey.self] }
        let sizes = links.map { $0.sizeThatFits(linkProposal) }
        let width = sizes.map(\.width).max() ?? 0
        let height = sizes.reduce(CGFloat(0)) { $0 + $1.height }
            + verticalSpacing * CGFloat(max(0, sizes.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        if fitsHorizontally(subviews, width: proposal.width ?? .infinity) {
            let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
            let totalWidth = sizes.reduce(CGFloat(0)) { $0 + $1.width }
                + horizontalSpacing * CGFloat(max(0, sizes.count - 1))
            var x = bounds.midX - totalWidth / 2
            for (subview, size) in zip(subviews, sizes) {
                subview.place(
                    at: CGPoint(x: x + size.width / 2, y: bounds.midY),
                    anchor: .center,
                    proposal: ProposedViewSize(size)
                )
                x += size.width + horizontalSpacing
            }
            return
        }
        let linkProposal = ProposedViewSize(width: bounds.width, height: nil)
        var y = bounds.minY
        for subview in subviews {
            if subview[IOSExportFooterLinksSeparatorKey.self] {
                subview.place(
                    at: CGPoint(x: bounds.midX, y: bounds.minY),
                    anchor: .center,
                    proposal: ProposedViewSize(.zero)
                )
                continue
            }
            let size = subview.sizeThatFits(linkProposal)
            subview.place(
                at: CGPoint(x: bounds.midX, y: y + size.height / 2),
                anchor: .center,
                proposal: ProposedViewSize(width: bounds.width, height: size.height)
            )
            y += size.height + verticalSpacing
        }
    }
}

/// The sheet's hero: a Design take and a Clone take drawn the way the app draws
/// audio (waveform cards in each mode's color, as on onboarding's ready page and
/// in History), fanned, with the export itself as a gold badge in the CTA's
/// color. The badge turns to a check once exports are unlocked.
private struct IOSExportEmblem: View {
    let isUnlocked: Bool

    @Environment(\.iosReduceTransparencyEnabled) private var reduceTransparency

    var body: some View {
        ZStack {
            take(tint: Theme.Brand.modeDesign, seed: 7)
                .rotationEffect(.degrees(-8))
                .offset(x: -28, y: 6)
            take(tint: Theme.Brand.modeClone, seed: 11)
                .rotationEffect(.degrees(6))
                .offset(x: 28, y: -4)
            badge
                .offset(x: 72, y: -40)
        }
        .frame(width: 210, height: 128)
    }

    private func take(tint: Color, seed: Int) -> some View {
        IOSWaveformBars(seed: seed, barCount: 16, tint: tint, style: .player)
            .frame(width: 76, height: 44)
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, 15)
            .background {
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .fill(Theme.Surface.stage)
                    .overlay {
                        RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                            .fill(Theme.accentSurface(tint))
                    }
            }
            .overlay {
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .stroke(Theme.accentStroke(tint), lineWidth: Theme.Stroke.standard)
            }
            .shadow(color: reduceTransparency ? .clear : Theme.Elevation.glowColor(tint), radius: 14)
            .shadow(color: Theme.Elevation.ctaDropColor, radius: Theme.Elevation.ctaDropRadius,
                    y: Theme.Elevation.ctaDropY)
    }

    private var badge: some View {
        Image(systemName: isUnlocked ? "checkmark" : "arrow.up")
            .font(.system(size: 17, weight: .bold))
            .foregroundStyle(Theme.Text.onAccent)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: 40, height: 40)
            .background {
                Circle().fill(Theme.accentGradient(Theme.Brand.gold))
            }
            // A canvas ring lifts the badge off the card it sits on.
            .overlay {
                Circle().stroke(Theme.Surface.canvas, lineWidth: 3)
            }
            .shadow(color: reduceTransparency ? .clear : Theme.Elevation.ctaGlowColor(Theme.Brand.gold),
                    radius: Theme.Elevation.ctaGlowRadius, y: Theme.Elevation.ctaGlowY)
    }
}
#endif
