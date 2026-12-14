import SwiftUI

/// Filee 标志性交互：把目标格式排成圆环，点选即应用（触摸版"甜甜圈"）
struct FormatDonutView: View {
    let formats: [ConversionFormat]
    @Binding var selected: ConversionFormat?
    let accent: Color
    let onSelect: (ConversionFormat) -> Void

    private let diameter: CGFloat = 240

    var body: some View {
        ZStack {
            // 圆环底
            Circle()
                .stroke(accent.opacity(0.15), lineWidth: 44)
                .frame(width: diameter * 0.72, height: diameter * 0.72)

            // 中心显示当前选择
            VStack(spacing: 2) {
                if let selected {
                    Text(selected.label)
                        .font(.title2)
                        .fontWeight(.bold)
                        .foregroundStyle(accent)
                    Text(selected.kind.title)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("选格式")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 110, height: 110)

            // 圆环切片
            ForEach(Array(formats.enumerated()), id: \.element.id) { index, format in
                donutSlice(format: format, index: index, count: formats.count)
            }
        }
        .frame(width: diameter, height: diameter)
    }

    private func donutSlice(format: ConversionFormat, index: Int, count: Int) -> some View {
        let angle = (Double(index) / Double(count)) * 360.0
        let radius = diameter * 0.36
        let isSelected = selected?.id == format.id

        return Button {
            selected = format
            onSelect(format)
        } label: {
            VStack(spacing: 2) {
                Image(systemName: symbol(for: format))
                    .font(.system(size: 16, weight: .semibold))
                Text(format.label)
                    .font(.system(size: 11, weight: .bold))
            }
            .frame(width: 58, height: 58)
            .background(
                Circle()
                    .fill(isSelected ? accent : Color(.systemBackground))
                    .shadow(color: .black.opacity(0.08), radius: 4, y: 2)
            )
            .overlay(
                Circle().stroke(isSelected ? accent : accent.opacity(0.35), lineWidth: isSelected ? 3 : 1)
            )
            .foregroundStyle(isSelected ? .white : accent)
        }
        .buttonStyle(.plain)
        .position(
            x: diameter / 2 + CGFloat(cos(angle * .pi / 180)) * radius,
            y: diameter / 2 + CGFloat(sin(angle * .pi / 180)) * radius
        )
        .accessibilityLabel("转换为 \(format.label)")
    }

    private func symbol(for format: ConversionFormat) -> String {
        switch format.ext.lowercased() {
        case "jpg", "jpeg", "png", "heic", "tiff", "bmp": return "photo"
        case "mp4", "mov", "m4v": return "video"
        case "m4a", "caf", "wav": return "waveform"
        case "pdf": return "doc.text"
        case "docx": return "doc"
        case "xlsx", "csv": return "tablecells"
        case "pptx": return "rectangle.on.rectangle"
        case "txt", "md": return "doc.plaintext"
        default: return "square.on.circle"
        }
    }
}
