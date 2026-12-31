import SwiftUI

struct BatteryIcon: View {
    @Environment(\.colorScheme) private var colorScheme
    let battery: HostStatus.Battery
    var scale: CGFloat = 1

    var body: some View {
        let isDark = colorScheme == .dark
        let ink = isDark ? Color.white : .black
        let isPluggedIn = battery.state != "discharging"
        let isLow = battery.percent <= 20 && !isPluggedIn

        HStack(spacing: scale) {
            HStack(spacing: 0) {
                Text(battery.percent, format: .number)
                    .font(.system(size: (battery.percent == 100 ? 9.5 : 11) * scale, weight: .bold))
                    .monospacedDigit()
                if isPluggedIn {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 8 * scale, weight: .bold))
                }
            }
            .fixedSize()
            .foregroundStyle(isDark && !isLow ? .black : .white)
            .frame(width: 30 * scale, height: 12.5 * scale)
            .background(alignment: .leading) {
                (isLow ? Color.red : ink)
                    .frame(width: 0.3 * Double(battery.percent) * scale)
            }
            .background(ink.opacity(0.42))
            .clipShape(.rect(cornerRadius: 4.2 * scale))
            UnevenRoundedRectangle(bottomTrailingRadius: 1.5 * scale, topTrailingRadius: 1.5 * scale)
                .fill(ink.opacity(0.42))
                .frame(width: 1.6 * scale, height: 4.5 * scale)
        }
        .accessibilityElement()
        .accessibilityLabel("Battery")
        .accessibilityValue("\(battery.percent) percent\(battery.state == "charging" ? ", charging" : "")")
    }
}
