import SwiftUI

/// Plan G2: a small line about sending a scan to Scanvas Studio: "Send to <computer> now" when automatic sending is
/// off and Studio is open, or how an automatic send is going. Shows nothing when there is nothing to say.
/// `onPage`: on the scan's page (opening it retries a pending send) rather than the finish screen.
struct StudioSendBanner: View {
    let projectID: UUID
    var onPage = true
    @ObservedObject private var sender = StudioAutoSend.shared
    @AppStorage(StudioAutoSend.codeKey) private var code = ""
    @State private var askCode = false
    @State private var typedCode = ""

    var body: some View {
        // A VStack (not a Group) so onAppear fires even when nothing is shown.
        VStack(spacing: 0) {
            if let status = sender.statuses[projectID] {
                content(status)
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color(white: 0.13), in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, onPage ? 16 : 0)
                    .padding(.bottom, onPage ? 8 : 0)
            }
        }
        .onAppear { if onPage { sender.pageOpened(projectID) } }
        .alert("Pairing code", isPresented: $askCode) {
            TextField("Code shown in Scanvas Studio", text: $typedCode).keyboardType(.numberPad)
            Button("Send") {
                let c = typedCode.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !c.isEmpty else { return }
                code = c
                sender.sendNow(projectID)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Type the 4-digit code shown in Scanvas Studio on the computer. It is kept for next time.")
        }
    }

    @ViewBuilder private func content(_ status: StudioSendStatus) -> some View {
        switch status {
        case .offer(let computer):
            VStack(alignment: .leading, spacing: 6) {
                Text(status.text).foregroundStyle(.secondary)
                HStack {
                    Button { tapped() } label: { Label("Send to \(computer) now", systemImage: "desktopcomputer") }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                    Button("Not now") { sender.dismissOffer(projectID) }
                        .buttonStyle(.bordered).controlSize(.small)
                }
            }
        case .sending(_, let fraction, _):
            VStack(alignment: .leading, spacing: 4) {
                Label(status.text, systemImage: "arrow.up.circle").monospacedDigit()
                ProgressView(value: fraction)
            }
        case .looking, .waiting:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(status.text)
            }
            .foregroundStyle(.secondary)
        case .sent:
            Label(status.text, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .stopped(let autoRetry):
            VStack(alignment: .leading, spacing: 6) {
                Label(status.text, systemImage: "pause.circle").foregroundStyle(.orange)
                if !autoRetry { retryButton }
            }
        case .failed:
            VStack(alignment: .leading, spacing: 6) {
                Label(status.text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                retryButton
            }
        case .notFound, .noCode, .refused:
            Label(status.text, systemImage: "wifi.exclamationmark").foregroundStyle(.secondary)
        }
    }

    private var retryButton: some View {
        Button { tapped() } label: { Label("Try again", systemImage: "arrow.clockwise") }
            .buttonStyle(.bordered).controlSize(.small)
    }

    private func tapped() {
        if code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            typedCode = ""
            askCode = true
        } else {
            sender.sendNow(projectID)
        }
    }
}
