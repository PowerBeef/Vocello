import Foundation

/// Pure presentation contract for model delivery. File transfer is the only lifecycle phase with
/// an honest denominator; verification and publication deliberately remain indeterminate.
struct IOSModelProgressPresentation: Equatable, Sendable {
    enum Indicator: Equatable, Sendable {
        case determinate(fraction: Double, accessibilityValue: String)
        case indeterminate
    }

    let indicator: Indicator
    let detail: String

    struct TransferAccounting: Equatable, Sendable {
        let completedBytes: Int64
        let totalBytes: Int64
        let reusedBytes: Int64
        let fraction: Double
    }

    /// Shared transfer-fraction accounting for both `IOSModelProgressPresentation` and
    /// `IOSModelInstallerViewModel` (R321-07 / BKL-39): subtracts preverified shared bytes
    /// from numerator and denominator when a known catalog size exceeds `reusedBytes`.
    static func transferAccounting(
        durableBytes: Int64,
        catalogBytes: Int64?,
        reusedBytes: Int64 = 0
    ) -> TransferAccounting? {
        guard let catalogBytes, catalogBytes > 0 else { return nil }
        let clampedDurable = min(max(durableBytes, 0), catalogBytes)
        let clampedReused = max(reusedBytes, 0)
        let effectiveReused = clampedReused > 0 && catalogBytes > clampedReused ? clampedReused : 0
        let transferTotal = catalogBytes - effectiveReused
        let transferCompleted = effectiveReused > 0
            ? max(0, clampedDurable - effectiveReused)
            : clampedDurable
        let fraction = min(max(Double(transferCompleted) / Double(transferTotal), 0), 1)
        return TransferAccounting(
            completedBytes: transferCompleted,
            totalBytes: transferTotal,
            reusedBytes: effectiveReused,
            fraction: fraction
        )
    }

    static func transfer(
        durableBytes: Int64,
        catalogBytes: Int64?,
        reusedBytes: Int64 = 0,
        bytesPerSecond: Int64? = nil,
        estimatedSecondsRemaining: Double? = nil,
        suffix: String? = nil,
        text: VocelloPresentationText = .init(),
        formatBytes: (Int64) -> String
    ) -> Self {
        let durableBytes = max(durableBytes, 0)
        let clampedReused = max(reusedBytes, 0)
        guard let catalogBytes, catalogBytes > 0,
              let accounting = transferAccounting(
                  durableBytes: durableBytes,
                  catalogBytes: catalogBytes,
                  reusedBytes: clampedReused
              ) else {
            let wireDownloaded = clampedReused > 0 ? max(0, durableBytes - clampedReused) : durableBytes
            var details = [text.downloadedBytes(formatBytes(wireDownloaded))]
            appendOptionalTransferDetails(
                to: &details,
                reusedBytes: clampedReused,
                bytesPerSecond: bytesPerSecond,
                estimatedSecondsRemaining: estimatedSecondsRemaining,
                suffix: suffix,
                text: text,
                formatBytes: formatBytes
            )
            return Self(indicator: .indeterminate, detail: details.joined(separator: " · "))
        }

        let visibleBytes = min(durableBytes, catalogBytes)
        if visibleBytes >= catalogBytes {
            return Self(
                indicator: .indeterminate,
                detail: text.downloadFinishing
            )
        }

        let percent = Int((accounting.fraction * 100).rounded(.down))
        var details = [
            text.downloadTransfer(
                percent,
                completed: formatBytes(accounting.completedBytes),
                total: formatBytes(accounting.totalBytes)
            )
        ]
        appendOptionalTransferDetails(
            to: &details,
            reusedBytes: accounting.reusedBytes,
            bytesPerSecond: bytesPerSecond,
            estimatedSecondsRemaining: estimatedSecondsRemaining,
            suffix: suffix,
            text: text,
            formatBytes: formatBytes
        )
        return Self(
            indicator: .determinate(
                fraction: accounting.fraction,
                accessibilityValue: text.downloadAccessibility(
                    percent,
                    completed: accounting.completedBytes,
                    total: accounting.totalBytes
                )
            ),
            detail: details.joined(separator: " · ")
        )
    }

    static let verification = Self(
        indicator: .indeterminate,
        detail: VocelloPresentationText.status(.checkingDownloadedFiles) + "."
    )

    static let installation = Self(
        indicator: .indeterminate,
        detail: VocelloPresentationText.status(.makingModelAvailableOffline) + "."
    )

    static func retrying(retryCount: Int, reason: String?, text: VocelloPresentationText = .init()) -> Self {
        let detail: String
        if let reason, !reason.isEmpty {
            detail = text.downloadRetryReason(max(1, retryCount), reason: reason)
        } else {
            detail = text.downloadRetry(max(1, retryCount))
        }
        return Self(indicator: .indeterminate, detail: detail)
    }

    /// Keeps an incomplete determinate rail visibly incomplete after pixel quantization while
    /// preserving the exact byte fraction in the presentation and accessibility contract.
    /// A segment no thicker than the rail itself is reserved at either end, so the rendered
    /// geometry remains within two percentage points on the 300-point model-management rail.
    static func visibleDeterminateFillWidth(
        fraction: Double,
        width: Double,
        thickness: Double
    ) -> Double {
        guard width.isFinite, width > 0 else { return 0 }
        let clamped = min(max(fraction.isFinite ? fraction : 0, 0), 1)
        guard clamped > 0 else { return 0 }
        guard clamped < 1 else { return width }
        let minimumSegment = min(max(thickness, 0), width / 2)
        return min(
            max(width * clamped, minimumSegment),
            width - minimumSegment
        )
    }

    private static func appendOptionalTransferDetails(
        to details: inout [String],
        reusedBytes: Int64,
        bytesPerSecond: Int64?,
        estimatedSecondsRemaining: Double?,
        suffix: String?,
        text: VocelloPresentationText,
        formatBytes: (Int64) -> String
    ) {
        if let bytesPerSecond, bytesPerSecond > 0 {
            details.append("\(formatBytes(bytesPerSecond))/s")
        }
        if let estimatedSecondsRemaining,
           estimatedSecondsRemaining.isFinite,
           estimatedSecondsRemaining > 0 {
            details.append(text.downloadRemaining(max(1, Int(estimatedSecondsRemaining.rounded()))))
        }
        if reusedBytes > 0 {
            details.append(text.downloadReusedShared(formatBytes(reusedBytes)))
        }
        if let suffix, !suffix.isEmpty {
            details.append(suffix)
        }
    }
}
