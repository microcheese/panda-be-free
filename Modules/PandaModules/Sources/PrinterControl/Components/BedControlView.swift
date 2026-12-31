import PandaUI
import SFSafeSymbols
import SwiftUI

struct BedControlView: View {
    let viewModel: ControlViewModel
    let stepDistance: Double

    var body: some View {
        VStack(spacing: 10) {
            Text("Z / Bed")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)

            VStack(spacing: 4) {
                DirectionalButton(systemSymbol: .chevronUp) {
                    viewModel.jogZ(distance: stepDistance)
                }
                .accessibilityLabel("Raise bed")

                Image(systemSymbol: .squareStack3dUp)
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .frame(width: 52, height: 52)
                    .accessibilityHidden(true)

                DirectionalButton(systemSymbol: .chevronDown) {
                    viewModel.jogZ(distance: -stepDistance)
                }
                .accessibilityLabel("Lower bed")
            }

            Button {
                viewModel.sendHomePlate()
            } label: {
                Image(systemSymbol: .arrowDownToLine)
                    .font(.title2)
                    .fontWeight(.semibold)
                    .frame(width: 52, height: 52)
                    .background(Color(.tertiarySystemGroupedBackground), in: Circle())
            }
            .buttonStyle(.plain)
        }
        .frame(width: 120)
    }
}

#Preview {
    BedControlView(viewModel: .preview, stepDistance: 1)
        .padding()
}
