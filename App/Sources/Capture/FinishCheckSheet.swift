import SwiftUI

/// The finish check (plan A5): shown when Finish is tapped on a Space scan whose photos leave too much of the
/// surface weak or unphotographed. "Keep scanning" goes back to the running scan; "Finish" saves as before.
/// With `shares` nil the check is still running (it took over `FinishCheckLimits.waitSeconds`): Finish works anyway.
struct FinishCheckSheet: View {
    let shares: CoverageShares?
    var onKeepScanning: () -> Void
    var onFinish: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Text("Before you finish").font(.headline)
            if let shares {
                summary(shares)
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Still checking coverage…")
                }
                Text("You can finish now without waiting.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Button { onKeepScanning() } label: {
                    Text("Keep scanning").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                Button { onFinish() } label: {
                    Text("Finish").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
        }
        .padding(24)
        .presentationDetents([.medium])
    }

    private func summary(_ shares: CoverageShares) -> some View {
        let p = shares.percentages
        return VStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                row(Circle().fill(Color.green.opacity(0.8)), "\(p.good)% well photographed")
                row(Circle().fill(Color.orange.opacity(0.85)), "\(p.weak)% weak")
                row(Circle().strokeBorder(Color.secondary, lineWidth: 1.5), "\(p.none)% not photographed")
            }
            .font(.body.monospacedDigit())
            .accessibilityElement(children: .combine)
            Text(shares.verdict)
                .font(.callout).multilineTextAlignment(.center)
            Text("Share of the scanned surface, by area. Green and amber are the coverage view's colours.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
    }

    private func row<S: View>(_ swatch: S, _ text: LocalizedStringKey) -> some View {
        HStack(spacing: 8) {
            swatch.frame(width: 12, height: 12)
            Text(text)
        }
    }
}
