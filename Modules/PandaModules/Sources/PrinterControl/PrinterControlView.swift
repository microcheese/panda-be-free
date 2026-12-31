import NavigatorUI
import Networking
import PandaModels
import PandaUI
import SFSafeSymbols
import Shimmer
import SwiftUI

public struct PrinterControlView: View {
    @State private var viewModel: ControlViewModel

    public init(
        mqttService: any MQTTServiceProtocol,
        cameraProvider: (any CameraStreamProviding)? = nil,
        isLightOn: Bool = false,
        printerState: PrinterState
    ) {
        _viewModel = State(initialValue: ControlViewModel(
            mqttService: mqttService,
            cameraProvider: cameraProvider,
            isLightOn: isLightOn,
            printerState: printerState
        ))
    }

    private var isLoading: Bool {
        viewModel.printerState.lastUpdated == nil
    }

    public var body: some View {
        ManagedNavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if let camera = viewModel.cameraProvider {
                        CameraCard(
                            cameraProvider: camera,
                            isLightOn: viewModel.isLightOn,
                            onToggleLight: { viewModel.toggleLight(on: $0) }
                        )
                        .redacted(reason: isLoading ? .placeholder : [])
                        .shimmering(active: isLoading)
                    }

                    if !viewModel.controlsEnabled, !isLoading {
                        Label(
                            "Controls are disabled while the printer is busy.",
                            systemSymbol: .exclamationmarkTriangleFill
                        )
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                    }

                    ControlCard(title: "Position", systemSymbol: .move3d) {
                        PositionControlsView(viewModel: viewModel)
                    }
                    .disabled(!viewModel.controlsEnabled)
                    .redacted(reason: isLoading ? .placeholder : [])
                    .shimmering(active: isLoading)

                    ControlCard(title: "Extruder", systemSymbol: .arrowDownToLine) {
                        ExtruderControlView(viewModel: viewModel)
                    }
                    .disabled(!viewModel.controlsEnabled)
                    .redacted(reason: isLoading ? .placeholder : [])
                    .shimmering(active: isLoading)
                }
                .padding()
                .frame(maxWidth: .infinity)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Control")
            .alert("Axes Not Homed", isPresented: $viewModel.showHomingWarning) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Please home all axes before moving to avoid damaging the printer.")
            }
            .alert("Nozzle Too Cold", isPresented: $viewModel.showExtruderTempWarning) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Please heat the nozzle to above 170°C before loading or unloading filament.")
            }
        }
    }
}

private struct PositionControlsView: View {
    let viewModel: ControlViewModel
    @State private var stepDistance = 1.0

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Step size")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                Picker("Step size", selection: $stepDistance) {
                    Text("1 mm").tag(1.0)
                    Text("10 mm").tag(10.0)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 16) {
                    JogPadView(viewModel: viewModel, stepDistance: stepDistance)
                    BedControlView(viewModel: viewModel, stepDistance: stepDistance)
                }

                VStack(spacing: 20) {
                    JogPadView(viewModel: viewModel, stepDistance: stepDistance)
                    BedControlView(viewModel: viewModel, stepDistance: stepDistance)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: 360)
        .frame(maxWidth: .infinity)
    }
}

#Preview {
    PrinterControlView(
        mqttService: MockMQTTService(),
        isLightOn: true,
        printerState: PrinterState()
    )
}

#Preview("Position controls") {
    PositionControlsView(viewModel: .preview)
        .padding()
        .frame(width: 350)
        .background(Color(.secondarySystemGroupedBackground))
}

#Preview("Compact position controls") {
    PositionControlsView(viewModel: .preview)
        .padding()
        .frame(width: 290)
        .background(Color(.secondarySystemGroupedBackground))
}
