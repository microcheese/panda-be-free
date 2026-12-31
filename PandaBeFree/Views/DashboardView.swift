import NavigatorUI
import PandaModels
import PandaUI
import Shimmer
import SwiftUI
import WidgetKit

private enum DashboardCameraSource: Hashable {
    case printer
    case external
}

struct DashboardView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Bindable var viewModel: DashboardViewModel
    @State private var isFullscreen = false
    @State private var showConnectionError = false
    @State private var connectionErrorMessage = ""
    @State private var cameraSource: DashboardCameraSource = .printer
    @AppStorage("customRTSPURL", store: UserDefaults(suiteName: SharedSettings.suiteName))
    private var customRTSPURL = ""

    private var hasExternalCamera: Bool {
        !customRTSPURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var selectedCameraProvider: any CameraStreamProviding {
        cameraSource == .external && hasExternalCamera
            ? viewModel.externalCameraManager
            : viewModel.cameraManager
    }

    private var isLoading: Bool {
        !viewModel.hasReceivedInitialData
    }

    var body: some View {
        ManagedNavigationStack {
            dashboardContent
                .navigationTitle("Dashboard")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Disconnect") {
                            viewModel.showDisconnectConfirmation = true
                        }
                        .confirmationDialog(
                            "Disconnect from Printer?",
                            isPresented: $viewModel.showDisconnectConfirmation
                        ) {
                            Button("Disconnect", role: .destructive) {
                                viewModel.clearConfigAndDisconnect()
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("This will disconnect from the printer and return to the setup screen.")
                        }
                    }
                }
        }
        .task {
            await viewModel.connectAll()
        }
        .onChange(of: customRTSPURL) { _, newURL in
            let trimmedURL = newURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedURL.isEmpty {
                cameraSource = .printer
                viewModel.disconnectExternalCamera()
            } else {
                viewModel.connectExternalCamera(streamURL: trimmedURL)
            }
        }
        .onChange(of: cameraSource) { _, newSource in
            guard newSource == .external, hasExternalCamera,
                  !viewModel.externalCameraManager.isStreaming,
                  viewModel.externalCameraManager.connectionState != .connecting else { return }
            viewModel.connectExternalCamera(streamURL: customRTSPURL)
        }
        .onChange(of: scenePhase) { _, newPhase in
            viewModel.handleScenePhase(newPhase)
        }
        .fullScreenCover(isPresented: $isFullscreen) {
            FullscreenCameraView(
                cameraProvider: selectedCameraProvider,
                isPresented: $isFullscreen,
                isLightOn: viewModel.chamberLightOn,
                onToggleLight: cameraSource == .printer && viewModel.isConnected
                    ? { viewModel.toggleLight(on: $0) }
                    : nil
            )
        }
        .onChange(of: viewModel.mqttConnectionState) { _, newState in
            if case let .error(message) = newState {
                connectionErrorMessage = message
                showConnectionError = true
            }
        }
        .alert("Connection Failed", isPresented: $showConnectionError) {
            Button("Retry", role: .cancel) {
                viewModel.disconnectAll()
                Task { await viewModel.connectAll() }
            }
            Button("Disconnect", role: .destructive) {
                viewModel.clearConfigAndDisconnect()
            }
        } message: {
            Text(connectionErrorMessage)
        }
    }

    private var dashboardContent: some View {
        ScrollView {
            VStack(spacing: 16) {
                DashboardCameraSection(
                    source: $cameraSource,
                    hasExternalCamera: hasExternalCamera,
                    printerCamera: viewModel.cameraManager,
                    externalCamera: viewModel.externalCameraManager,
                    externalConnectionState: viewModel.externalCameraManager.connectionState,
                    isLightOn: viewModel.chamberLightOn,
                    onToggleLight: viewModel.isConnected ? { viewModel.toggleLight(on: $0) } : nil,
                    onRetryExternal: {
                        viewModel.connectExternalCamera(streamURL: customRTSPURL)
                    },
                    onTapFullscreen: { isFullscreen = true }
                )
                .redacted(reason: isLoading && cameraSource == .printer ? .placeholder : [])
                .shimmering(active: isLoading && cameraSource == .printer)

                PrintProgressSection(state: viewModel.contentState)
                    .redacted(reason: isLoading ? .placeholder : [])
                    .shimmering(active: isLoading)

                if viewModel.printerState.gcodeState == "RUNNING",
                   viewModel.activePrintCache.hasData || viewModel.activePrintCache.isLoading
                {
                    ActivePrintInfoCard(cache: viewModel.activePrintCache)
                }

                TemperatureSection(viewModel: viewModel)
                    .redacted(reason: isLoading ? .placeholder : [])
                    .shimmering(active: isLoading)

                FanSection(viewModel: viewModel)
                    .redacted(reason: isLoading ? .placeholder : [])
                    .shimmering(active: isLoading)

                if viewModel.isConnected && !viewModel.printerState.amsUnits.isEmpty {
                    ForEach(viewModel.printerState.amsUnits) { amsUnit in
                        AMSSection(viewModel: viewModel, amsUnit: amsUnit)
                    }
                }

                if viewModel.isPrinting || viewModel.canResume {
                    PrinterControlsSection(viewModel: viewModel)
                }

                if viewModel.isPrinting {
                    SpeedControlSection(viewModel: viewModel)
                }
            }
            .padding()
            .frame(maxWidth: .infinity)
        }
        .background(Color(.systemGroupedBackground))
        .refreshable {
            viewModel.disconnectAll()
            async let connect: Void = viewModel.connectAll()
            async let minDelay: Void = { try? await Task.sleep(for: .seconds(1)) }()
            _ = await (connect, minDelay)
        }
        .sheet(isPresented: $viewModel.showDryingSheet) {
            DryingSheet(viewModel: viewModel)
        }
        .sheet(isPresented: $viewModel.showFilamentEditSheet) {
            FilamentEditSheet(viewModel: viewModel)
        }
        .alert("Stop Drying", isPresented: $viewModel.showStopDryingConfirmation) {
            Button("Stop", role: .destructive) { viewModel.stopDrying() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Are you sure you want to stop the drying cycle?")
        }
    }
}

private struct DashboardCameraSection: View {
    @Binding var source: DashboardCameraSource
    let hasExternalCamera: Bool
    let printerCamera: any CameraStreamProviding
    let externalCamera: any CameraStreamProviding
    let externalConnectionState: CameraConnectionState
    let isLightOn: Bool
    let onToggleLight: ((Bool) -> Void)?
    let onRetryExternal: () -> Void
    let onTapFullscreen: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            if hasExternalCamera {
                Picker("Camera source", selection: $source) {
                    Text("Printer").tag(DashboardCameraSource.printer)
                    Text("RTSP stream").tag(DashboardCameraSource.external)
                }
                .pickerStyle(.segmented)
            }

            if source == .external, hasExternalCamera {
                CameraCard(
                    cameraProvider: externalCamera,
                    onTapFullscreen: onTapFullscreen
                )

                if case let .error(message) = externalConnectionState {
                    VStack(spacing: 8) {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)

                        Button("Retry RTSP stream", systemImage: "arrow.clockwise") {
                            onRetryExternal()
                        }
                        .buttonStyle(.bordered)
                    }
                }
            } else {
                CameraCard(
                    cameraProvider: printerCamera,
                    isLightOn: isLightOn,
                    onToggleLight: onToggleLight,
                    onTapFullscreen: onTapFullscreen
                )
            }
        }
    }
}

#Preview {
    DashboardView(viewModel: .preview)
}
