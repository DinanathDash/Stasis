import Observation
import SwiftUI

@MainActor
@Observable
class NotchHUDState {
    var isVisible: Bool = false
    var statusText: String = ""
    var batteryLevel: Int = 0
    var chargingMode: ChargingMode = .discharging
    var isLowPowerModeEnabled: Bool = false

    @ObservationIgnored private var cachedStatusText: String?
    @ObservationIgnored private var cachedTextWidth: CGFloat = 0
    private static let statusFont = NSFont.systemFont(ofSize: 13, weight: .medium)

    private func measuredStatusTextWidth() -> CGFloat {
        if cachedStatusText == statusText {
            return cachedTextWidth
        }
        let width = (statusText as NSString).boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
            options: .usesLineFragmentOrigin,
            attributes: [.font: Self.statusFont],
            context: nil
        ).width
        cachedStatusText = statusText
        cachedTextWidth = width
        return width
    }

    // Dynamic metrics for an asymmetric pill that wraps perfectly tightly around content
    // but uses a visual offset to keep the physical hardware notch dead center

    var leftContentWidth: CGFloat {
        if !isVisible {
            return 0
        }
        // 20pt outer padding + text width + 16pt inner padding
        return 20 + ceil(measuredStatusTextWidth()) + 16
    }

    var rightContentWidth: CGFloat {
        if !isVisible {
            return 0
        }
        // 16pt inner padding + battery icon + 16pt outer padding
        return 16 + 60 + 16 // battery is around 60 wide
    }

    /// Math to keep the gap perfectly centered on screen despite an asymmetrical shape
    var correctionOffset: CGFloat {
        if !isVisible {
            return 0
        }
        // Math to keep the 180 gap perfectly centered on screen despite an asymmetrical shape
        return (rightContentWidth - leftContentWidth) / 2
    }
}

struct ChargingNotchView: View {
    var state: NotchHUDState
    var notchWidth: CGFloat = 180

    var dynamicWidth: CGFloat {
        if !state.isVisible {
            return notchWidth
        }
        return state.leftContentWidth + notchWidth + state.rightContentWidth
    }

    var body: some View {
        let notchShape = NotchShape()
        HStack(spacing: 0) {
            // LEFT SIDE: Text
            Text(state.statusText)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(.white) // Always dark theme
                .fixedSize(horizontal: true, vertical: false) // Prevent truncation during animation
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.trailing, 16)
                .frame(width: state.isVisible ? state.leftContentWidth : 0)
                .clipped()

            // CENTER: The physical notch width
            Spacer()
                .frame(width: notchWidth)

            // RIGHT SIDE: Battery
            BatteryIndicatorView(
                batteryLevel: state.batteryLevel,
                chargingMode: state.chargingMode,
                isLowPowerModeEnabled: state.isLowPowerModeEnabled,
                batteryPercentageVisibility: .nextToIcon,
                showState: true
            )
            .colorScheme(.dark) // Always dark theme
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 16)
            .frame(width: state.isVisible ? state.rightContentWidth : 0)
            .clipped()
        }
        // Use dynamically calculated asymmetric width that perfectly wraps content
        .frame(width: dynamicWidth)
        .frame(maxHeight: .infinity)
        // Background and clip shape MUST be applied BEFORE offset so they perfectly wrap the asymmetric content
        .background(notchShape.fill(.black))
        .clipShape(notchShape)
        // Offset the entire capsule so the 180 gap remains perfectly dead center on the physical hardware notch
        .offset(x: state.correctionOffset)
        // Improved bouncy spring animation (response: 0.4, dampingFraction: 0.6)
        .animation(.spring(response: 0.4, dampingFraction: 0.6), value: state.isVisible)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}
