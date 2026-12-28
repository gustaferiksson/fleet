import SwiftUI

struct HostTile: View {
    let summary: HostSummary
    let isWide: Bool
    let isSmall: Bool

    var body: some View {
        let health = summary.health
        let isRow = isWide || isSmall
        let layout = isRow ? AnyLayout(HStackLayout(spacing: isSmall ? 10 : 16)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 12))

        layout {
            DevicePhoto(model: summary.model, health: health)
                .frame(width: isSmall ? 44 : isWide ? 104 : nil, height: isSmall ? 34 : isWide ? 66 : 84)
                .frame(maxWidth: isRow ? nil : .infinity)

            VStack(alignment: .leading, spacing: 2) {
                Text(summary.host.displayName)
                    .font(isSmall ? .subheadline.bold() : .headline)
                    .lineLimit(1)
                    .padding(.trailing, isRow ? 16 : 0)

                ViewThatFits(in: .horizontal) {
                    Text(summary.problem ?? health.title)
                    Text(health.title)
                }
                .font(isSmall ? .footnote : .subheadline)
                .foregroundStyle(health == .ok || health == .asleep ? .secondary : .primary)
                .lineLimit(1)

                if !isSmall {
                    detail
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(isSmall ? 12 : 16)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.card, in: .rect(cornerRadius: isSmall ? 20 : 26))
        .overlay(alignment: .topTrailing) {
            Circle()
                .fill(health.color)
                .frame(width: 10, height: 10)
                .padding(isSmall ? 12 : 16)
        }
        #if os(macOS)
        .contentShape([.interaction, .focusEffect], .rect(cornerRadius: isSmall ? 20 : 26))
        #else
        .contentShape([.interaction, .contextMenuPreview], .rect(cornerRadius: isSmall ? 20 : 26))
        #endif
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var detail: some View {
        let health = summary.health
        let lastSeen = summary.lastSeen
        let isStale = lastSeen.map { $0 < .now - 120 } ?? false
        if !isStale, health != .unreachable, health != .asleep, let usage = summary.usage {
            Text(usage)
                .monospacedDigit()
        } else if let lastSeen {
            Text("Last seen \(Text(lastSeen, format: .relative(presentation: .numeric, unitsStyle: .narrow)))")
        } else {
            Text(summary.host.address)
        }
    }
}
