import SwiftUI

struct SLRow: View {
    let icon: String
    var tint: Color = SLTheme.accent
    let title: String
    var subtitle: String?
    var value: String?
    var showsChevron: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.primary)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 6)

            if let value {
                Text(value)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.secondary.opacity(0.4))
            }
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}

struct SLInfoCard: View {
    let title: String
    let rows: [(String, String)]

    var body: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                ForEach(rows, id: \.0) { pair in
                    HStack(alignment: .top) {
                        Text(pair.0)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(width: 88, alignment: .leading)
                        Text(pair.1)
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }
}