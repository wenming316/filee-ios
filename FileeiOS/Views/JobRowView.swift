import SwiftUI
import QuickLook

struct JobRowView: View {
    let job: ConversionJob
    let accent: Color
    @State private var previewURL: URL?
    // 图标尺寸跟随 Dynamic Type，用户放大字号时不会被固定 34pt 挤住。
    @ScaledMetric(relativeTo: .body) private var iconSize: CGFloat = 34

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: job.kind.symbol)
                .font(.title3)
                .foregroundStyle(accent)
                .frame(width: iconSize, height: iconSize)
                .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 4) {
                Text(job.sourceName)
                    .font(.subheadline)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    statusBadge
                    Text("→ \(job.target.label)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if case .converting = job.status {
                    ProgressView(value: job.progress)
                        .tint(accent)
                }
            }

            Spacer()

            if case .done = job.status, !job.outputURLs.isEmpty {
                HStack(spacing: 4) {
                    Button {
                        previewURL = job.outputURLs[0]
                    } label: {
                        Image(systemName: "eye")
                    }
                    ShareLink(item: job.outputURLs[0]) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                .buttonStyle(.borderless)
                .foregroundStyle(accent)
            }
        }
        .padding(.vertical, 6)
        .quickLookPreview($previewURL)
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch job.status {
        case .waiting:
            Text("待转换").font(.caption2).foregroundStyle(.secondary)
        case .converting:
            if let stage = job.stageText, !stage.isEmpty {
                Text(stage).font(.caption2).foregroundStyle(accent)
            } else {
                Text("转换中 \(Int(job.progress * 100))%").font(.caption2).foregroundStyle(accent)
            }
        case .done:
            Label("完成", systemImage: "checkmark.circle.fill")
                .font(.caption2).foregroundStyle(.green)
        case .failed(let msg):
            Text(msg).font(.caption2).foregroundStyle(.red).lineLimit(2)
        }
    }
}
