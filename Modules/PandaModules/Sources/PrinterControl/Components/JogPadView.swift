import PandaUI
import SFSafeSymbols
import SwiftUI

struct JogPadView: View {
    let viewModel: ControlViewModel
    let stepDistance: Double

    var body: some View {
        VStack(spacing: 10) {
            Text("X / Y")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)

            VStack(spacing: 4) {
                DirectionalButton(systemSymbol: .chevronUp) {
                    viewModel.jogY(distance: -stepDistance)
                }
                .accessibilityLabel("Move Y backward")

                HStack(spacing: 4) {
                    DirectionalButton(systemSymbol: .chevronLeft) {
                        viewModel.jogX(distance: -stepDistance)
                    }
                    .accessibilityLabel("Move X left")

                    Button {
                        viewModel.homeAll()
                    } label: {
                        Image(systemSymbol: .houseFill)
                            .font(.title3)
                            .frame(width: 52, height: 52)
                            .background(Color.accentColor.opacity(0.12), in: Circle())
                    }
                    .accessibilityLabel("Home All")
                    .buttonStyle(.plain)

                    DirectionalButton(systemSymbol: .chevronRight) {
                        viewModel.jogX(distance: stepDistance)
                    }
                    .accessibilityLabel("Move X right")
                }

                DirectionalButton(systemSymbol: .chevronDown) {
                    viewModel.jogY(distance: stepDistance)
                }
                .accessibilityLabel("Move Y forward")
            }
        }
    }
}

#Preview {
    JogPadView(viewModel: .preview, stepDistance: 1)
        .padding()
}
