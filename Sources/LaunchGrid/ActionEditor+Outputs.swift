import AppKit
import SwiftUI
import LaunchGridCore

/// The keywords as tokens, as search will match them.
struct KeywordTokens: View {
    let keywords: [String]

    var body: some View {
        if !keywords.isEmpty {
            HStack(spacing: 4) {
                ForEach(keywords, id: \.self) { k in
                    Text(k)
                        .font(.caption.monospaced())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.18), in: Capsule())
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("Keywords: \(keywords.formatted(.list(type: .and)))"))
        }
    }
}

/// What an action's last background run printed (the last 4 KB of each output) and how it
/// ended, from the tile's Show Last Output….
struct LastOutputView: View {
    let name: String
    let result: RunResult
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(status)
            } icon: {
                Image(systemName: result.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(result.succeeded ? .green : .orange)
            }
            .font(.headline)
            .accessibilityElement(children: .combine)
            OutputBox(title: String(localized: "Output"), text: result.output)
            OutputBox(title: String(localized: "Errors"), text: result.errorOutput)
            HStack {
                Text("Only the last 4 KB of each is kept.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Close") { close() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(minWidth: 480, idealWidth: 560, minHeight: 360, idealHeight: 460)
    }

    private var status: String {
        let time = result.endedAt.formatted(date: .omitted, time: .standard)
        return switch result.ending {
        case .exited(0): String(localized: "\(name) finished at \(time)")
        case .stopped: String(localized: "\(name) was stopped at \(time)")
        default: String(localized: "\(name) failed at \(time): \(result.summary)")
        }
    }

    private struct OutputBox: View {
        let title: String
        let text: String

        var body: some View {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold))
                ScrollView {
                    Text(verbatim: text.isEmpty ? String(localized: "(none)") : text)
                        .font(.callout.monospaced())
                        .foregroundStyle(text.isEmpty ? .secondary : .primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
                .accessibilityLabel(Text(title))
            }
        }
    }
}
