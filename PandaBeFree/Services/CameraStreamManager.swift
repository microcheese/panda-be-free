import CoreMedia
import CoreVideo
import CryptoKit
import Foundation
import Network
import os
import PandaLogger
import PandaModels
import PandaUI
import UIKit
import VideoToolbox

private let logCategory = "Camera"

/// CVBuffer is an immutable, thread-safe Core Foundation type.
extension CVBuffer: @retroactive @unchecked Sendable {}

enum CameraConnectionState: Equatable {
    case disconnected
    case connecting
    case streaming
    case error(String)
}

private enum RTSPVideoCodec: Equatable, Sendable {
    case h264
    case h265
}

private struct RTSPStreamConfiguration: Sendable {
    let host: String
    let port: UInt16
    let requestURL: String
    let username: String
    let password: String
    let usesTLS: Bool

    static func bambu(ip: String, accessCode: String) -> RTSPStreamConfiguration {
        RTSPStreamConfiguration(
            host: ip,
            port: 322,
            requestURL: "rtsps://\(ip):322/streaming/live/1",
            username: "bblp",
            password: accessCode,
            usesTLS: true
        )
    }

    static func custom(urlString: String) -> RTSPStreamConfiguration? {
        guard var components = URLComponents(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(),
              scheme == "rtsp" || scheme == "rtsps",
              let host = components.host,
              !host.isEmpty
        else { return nil }

        let username = components.user?.removingPercentEncoding ?? ""
        let password = components.password?.removingPercentEncoding ?? ""
        let port = components.port ?? (scheme == "rtsps" ? 322 : 554)
        guard let networkPort = UInt16(exactly: port) else { return nil }

        components.user = nil
        components.password = nil
        guard let requestURL = components.string else { return nil }

        return RTSPStreamConfiguration(
            host: host,
            port: networkPort,
            requestURL: requestURL,
            username: username,
            password: password,
            usesTLS: scheme == "rtsps"
        )
    }
}

@MainActor
@Observable
final class CameraStreamManager: CameraStreamProviding {
    var isStreaming: Bool {
        connectionState == .streaming
    }

    var isConnecting: Bool {
        connectionState == .connecting
    }

    var connectionState: CameraConnectionState = .disconnected
    var currentFrame: UIImage?

    private var connection: NWConnection?
    // nonisolated(unsafe) allows cancellation from deinit; Task.cancel() is thread-safe.
    // swiftformat:disable:next nonisolatedUnsafe
    @ObservationIgnored private nonisolated(unsafe) var rtspReconnectTask: Task<Void, Never>?
    // swiftformat:disable:next nonisolatedUnsafe
    @ObservationIgnored private nonisolated(unsafe) var streamTask: Task<Void, Never>?
    private var rtspReconnectAttempt = 0
    private var rtspStreamStartedAt: Date?
    private var decompressionSession: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var videoCodec: RTSPVideoCodec = .h264
    private var vpsData: Data?
    private var spsData: Data?
    private var ppsData: Data?

    func connect(ip: String, accessCode: String, printerType: PrinterType = .auto) {
        disconnect()
        connectionState = .connecting

        switch printerType {
        case .tcp:
            connectTCP(ip: ip, accessCode: accessCode)
        case .rtsp:
            connectRTSP(configuration: .bambu(ip: ip, accessCode: accessCode))
        case .auto:
            // Try TCP/6000 first, fall back to RTSP/322
            connectWithAutoDetect(ip: ip, accessCode: accessCode)
        }
    }

    func connect(streamURL: String) {
        disconnect()
        guard let configuration = RTSPStreamConfiguration.custom(urlString: streamURL) else {
            connectionState = .error(String(localized: "Enter a valid RTSP or RTSPS stream URL."))
            return
        }
        connectionState = .connecting
        connectRTSP(configuration: configuration)
    }

    deinit {
        streamTask?.cancel()
        rtspReconnectTask?.cancel()
    }

    func disconnect() {
        streamTask?.cancel()
        streamTask = nil
        rtspReconnectTask?.cancel()
        rtspReconnectTask = nil
        rtspReconnectAttempt = 0
        rtspStreamStartedAt = nil
        connection?.cancel()
        connection = nil
        resetDecoder()
        connectionState = .disconnected
        currentFrame = nil
    }

    private func resetDecoder() {
        if let session = decompressionSession {
            VTDecompressionSessionInvalidate(session)
            decompressionSession = nil
        }
        formatDescription = nil
        videoCodec = .h264
        vpsData = nil
        spsData = nil
        ppsData = nil
    }

    // MARK: - Auto-Detect

    private func connectWithAutoDetect(ip: String, accessCode: String) {
        streamTask = Task { [weak self] in
            guard let self else { return }

            // Try TCP/6000 with a short timeout
            let tcpConnection = await self.tryTLSConnect(host: ip, port: 6000, timeout: 3)
            if let conn = tcpConnection {
                self.connection = conn
                await self.performTCPStreaming(ip: ip, accessCode: accessCode, connection: conn)
                return
            }

            guard !Task.isCancelled else { return }

            // Fall back to RTSP/322
            appLog(.warning, category: logCategory, "TCP/6000 unavailable, falling back to RTSP/322")
            self.connectRTSP(configuration: .bambu(ip: ip, accessCode: accessCode))
        }
    }

    private func tryTLSConnect(host: String, port: UInt16, timeout: TimeInterval) async -> NWConnection? {
        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(
            tlsOptions.securityProtocolOptions,
            { _, _, completionHandler in completionHandler(true) },
            DispatchQueue.global()
        )

        let params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        let conn = NWConnection(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(integerLiteral: port),
            using: params
        )

        return await withCheckedContinuation { cont in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            conn.stateUpdateHandler = { state in
                let shouldHandle = resumed.withLock { r -> Bool in
                    guard !r else { return false }
                    r = true
                    return true
                }
                guard shouldHandle else { return }
                switch state {
                case .ready:
                    cont.resume(returning: conn)
                case .failed, .waiting:
                    conn.cancel()
                    cont.resume(returning: nil)
                default:
                    resumed.withLock { $0 = false }
                }
            }
            conn.start(queue: DispatchQueue.global())

            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                let shouldHandle = resumed.withLock { r -> Bool in
                    guard !r else { return false }
                    r = true
                    return true
                }
                guard shouldHandle else { return }
                conn.cancel()
                cont.resume(returning: nil)
            }
        }
    }

    // MARK: - TCP/6000 Streaming (A1/P1)

    private func connectTCP(ip: String, accessCode: String) {
        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(
            tlsOptions.securityProtocolOptions,
            { _, _, completionHandler in completionHandler(true) },
            .main
        )

        let params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        let conn = NWConnection(
            host: NWEndpoint.Host(ip),
            port: NWEndpoint.Port(integerLiteral: 6000),
            using: params
        )
        self.connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                self?.handleTCPConnectionState(state, ip: ip, accessCode: accessCode)
            }
        }

        conn.start(queue: .main)
    }

    private func handleTCPConnectionState(
        _ state: NWConnection.State,
        ip: String,
        accessCode: String
    ) {
        switch state {
        case .ready:
            appLog(.info, category: logCategory, "TLS connection established to \(ip):6000")
            let conn = self.connection!
            streamTask = Task { [weak self] in
                await self?.performTCPStreaming(ip: ip, accessCode: accessCode, connection: conn)
            }
        case let .failed(error):
            appLog(.error, category: logCategory, "TCP connection failed: \(error.localizedDescription)")
            connectionState = .error(String(localized: "Connection failed: \(error.localizedDescription)"))
        case .waiting:
            connectionState = .error(String(localized: "Printer unreachable. Check IP address and that printer is on."))
        default:
            break
        }
    }

    private nonisolated func performTCPStreaming(ip _: String, accessCode: String, connection: NWConnection) async {
        // Build 80-byte auth packet
        var authPacket = Data(count: 80)
        authPacket[0] = 0x40; authPacket[1] = 0x00; authPacket[2] = 0x00; authPacket[3] = 0x00
        authPacket[4] = 0x00; authPacket[5] = 0x30; authPacket[6] = 0x00; authPacket[7] = 0x00
        let usernameBytes = Array("bblp".utf8)
        for (i, byte) in usernameBytes.enumerated() {
            authPacket[16 + i] = byte
        }
        let passwordBytes = Array(accessCode.utf8)
        for (i, byte) in passwordBytes.prefix(32).enumerated() {
            authPacket[48 + i] = byte
        }

        do {
            // Send auth
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                connection.send(content: authPacket, completion: .contentProcessed { error in
                    if let error { cont.resume(throwing: error) }
                    else { cont.resume() }
                })
            }

            // Continuous JPEG frame loop
            while !Task.isCancelled {
                // Read 16-byte frame header
                let header = try await receiveExactly(connection: connection, length: 16)
                let jpegLength = Int(header[0]) | (Int(header[1]) << 8)
                    | (Int(header[2]) << 16) | (Int(header[3]) << 24)

                guard jpegLength > 0, jpegLength < 10_000_000 else {
                    await MainActor.run {
                        self.connectionState = .error(String(localized: "Authentication failed. Check your access code."))
                    }
                    return
                }

                // Read JPEG payload
                let jpegData = try await receiveExactly(connection: connection, length: jpegLength)

                guard jpegData.count >= 2, jpegData[0] == 0xFF, jpegData[1] == 0xD8,
                      let image = UIImage(data: jpegData)
                else { continue }

                await MainActor.run {
                    if self.connectionState != .streaming {
                        self.connectionState = .streaming
                    }
                    self.currentFrame = image
                }
            }
        } catch {
            if !Task.isCancelled {
                await MainActor.run {
                    appLog(.error, category: logCategory, "TCP stream error: \(error.localizedDescription)")
                    self.connectionState = .error(String(localized: "Stream error: \(error.localizedDescription)"))
                }
            }
        }
    }

    private nonisolated func receiveExactly(connection: NWConnection, length: Int) async throws -> Data {
        var buffer = Data()
        while buffer.count < length {
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                connection.receive(
                    minimumIncompleteLength: 1,
                    maximumLength: min(65536, length - buffer.count)
                ) { data, _, _, error in
                    if let error { cont.resume(throwing: error) }
                    else if let data, !data.isEmpty { cont.resume(returning: data) }
                    else { cont.resume(throwing: NWError.posix(.ECONNRESET)) }
                }
            }
            buffer.append(chunk)
        }
        return buffer
    }

    // MARK: - RTSP/322 Connection (X1/P2S)

    private func connectRTSP(configuration: RTSPStreamConfiguration) {
        let tlsOptions: NWProtocolTLS.Options? = if configuration.usesTLS {
            NWProtocolTLS.Options()
        } else {
            nil
        }
        if let tlsOptions {
            sec_protocol_options_set_verify_block(
                tlsOptions.securityProtocolOptions,
                { _, _, completionHandler in completionHandler(true) },
                .main
            )
        }

        let params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        let conn = NWConnection(
            host: NWEndpoint.Host(configuration.host),
            port: NWEndpoint.Port(integerLiteral: configuration.port),
            using: params
        )
        connection = conn

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            Task { @MainActor in
                guard let conn else { return }
                self?.handleRTSPConnectionState(state, configuration: configuration, connection: conn)
            }
        }

        conn.start(queue: .main)
    }

    private func handleRTSPConnectionState(
        _ state: NWConnection.State,
        configuration: RTSPStreamConfiguration,
        connection activeConnection: NWConnection
    ) {
        guard connection === activeConnection else { return }

        switch state {
        case .ready:
            let transport = configuration.usesTLS ? "RTSPS" : "RTSP"
            appLog(.info, category: logCategory, "\(transport) connection established to \(configuration.host):\(configuration.port)")
            streamTask = Task { [weak self] in
                await self?.performRTSPStreaming(configuration: configuration, connection: activeConnection)
            }
        case let .failed(error), let .waiting(error):
            scheduleRTSPReconnect(
                configuration: configuration,
                connection: activeConnection,
                reason: error.localizedDescription
            )
        default:
            break
        }
    }

    private func scheduleRTSPReconnect(
        configuration: RTSPStreamConfiguration,
        connection failedConnection: NWConnection,
        reason: String
    ) {
        guard connection === failedConnection else { return }

        if let rtspStreamStartedAt, Date.now.timeIntervalSince(rtspStreamStartedAt) >= 30 {
            rtspReconnectAttempt = 0
        }
        rtspStreamStartedAt = nil
        failedConnection.cancel()
        connection = nil
        streamTask?.cancel()
        streamTask = nil
        resetDecoder()
        currentFrame = nil

        let delay = min(30, 1 << rtspReconnectAttempt)
        rtspReconnectAttempt = min(rtspReconnectAttempt + 1, 5)
        connectionState = .connecting
        appLog(.warning, category: logCategory, "RTSP connection lost: \(reason). Retrying in \(delay)s")
        rtspReconnectTask?.cancel()
        rtspReconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.rtspReconnectTask = nil
            guard self.connection == nil, self.connectionState == .connecting else { return }
            self.connectRTSP(configuration: configuration)
        }
    }

    // MARK: - H.264 Decoder Setup

    private func configureDecoder(sps: Data, pps: Data) {
        guard sps != spsData || pps != ppsData else { return }
        spsData = sps
        ppsData = pps

        if let old = decompressionSession {
            VTDecompressionSessionInvalidate(old)
            decompressionSession = nil
        }
        formatDescription = nil

        var desc: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsPtr in
            pps.withUnsafeBytes { ppsPtr in
                var paramSets: [UnsafePointer<UInt8>] = [
                    spsPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    ppsPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                ]
                var sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil,
                    parameterSetCount: 2,
                    parameterSetPointers: &paramSets,
                    parameterSetSizes: &sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &desc
                )
            }
        }

        guard status == noErr, let desc else {
            appLog(.error, category: logCategory, "Failed to create format description: \(status)")
            return
        }
        formatDescription = desc

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]

        var session: VTDecompressionSession?
        let sessionStatus = VTDecompressionSessionCreate(
            allocator: nil,
            formatDescription: desc,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )

        guard sessionStatus == noErr, let session else {
            appLog(.error, category: logCategory, "Failed to create decompression session: \(sessionStatus)")
            return
        }
        decompressionSession = session
        appLog(.info, category: logCategory, "H.264 decoder session created")
    }

    private func configureHEVCDecoder(vps: Data, sps: Data, pps: Data) {
        guard vps != vpsData || sps != spsData || pps != ppsData else { return }
        vpsData = vps
        spsData = sps
        ppsData = pps

        if let old = decompressionSession {
            VTDecompressionSessionInvalidate(old)
            decompressionSession = nil
        }
        formatDescription = nil

        var desc: CMVideoFormatDescription?
        let status = vps.withUnsafeBytes { vpsPtr in
            sps.withUnsafeBytes { spsPtr in
                pps.withUnsafeBytes { ppsPtr in
                    var parameterSets: [UnsafePointer<UInt8>] = [
                        vpsPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        spsPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        ppsPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    ]
                    var sizes = [vps.count, sps.count, pps.count]
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: nil,
                        parameterSetCount: parameterSets.count,
                        parameterSetPointers: &parameterSets,
                        parameterSetSizes: &sizes,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &desc
                    )
                }
            }
        }

        guard status == noErr, let desc else {
            appLog(.error, category: logCategory, "Failed to create HEVC format description: \(status)")
            return
        }
        formatDescription = desc

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]
        var session: VTDecompressionSession?
        let sessionStatus = VTDecompressionSessionCreate(
            allocator: nil,
            formatDescription: desc,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )

        guard sessionStatus == noErr, let session else {
            appLog(.error, category: logCategory, "Failed to create HEVC decompression session: \(sessionStatus)")
            return
        }
        decompressionSession = session
        appLog(.info, category: logCategory, "H.265 decoder session created")
    }

    private func decodeNALUnit(_ nalData: Data) {
        switch videoCodec {
        case .h264:
            decodeH264NALUnit(nalData)
        case .h265:
            decodeHEVCNALUnit(nalData)
        }
    }

    private func decodeH264NALUnit(_ nalData: Data) {
        guard !nalData.isEmpty else { return }

        let nalType = nalData[nalData.startIndex] & 0x1F

        // Many RTSP cameras send SPS/PPS only in-band. Cache them before
        // requiring an initialized decoder so the first IDR frame can start it.
        if nalType == 7 {
            if let pps = ppsData {
                configureDecoder(sps: nalData, pps: pps)
            } else {
                spsData = nalData
            }
            return
        }
        if nalType == 8 {
            if let sps = spsData {
                configureDecoder(sps: sps, pps: nalData)
            } else {
                ppsData = nalData
            }
            return
        }

        // Only decode slice NALs (1 = non-IDR, 5 = IDR)
        guard nalType == 1 || nalType == 5 else { return }
        decodeVideoNALUnit(nalData)
    }

    private func decodeHEVCNALUnit(_ nalData: Data) {
        guard nalData.count >= 2 else { return }

        let nalType = (nalData[nalData.startIndex] >> 1) & 0x3F
        switch nalType {
        case 32:
            if let sps = spsData, let pps = ppsData {
                configureHEVCDecoder(vps: nalData, sps: sps, pps: pps)
            } else {
                vpsData = nalData
            }
        case 33:
            if let vps = vpsData, let pps = ppsData {
                configureHEVCDecoder(vps: vps, sps: nalData, pps: pps)
            } else {
                spsData = nalData
            }
        case 34:
            if let vps = vpsData, let sps = spsData {
                configureHEVCDecoder(vps: vps, sps: sps, pps: nalData)
            } else {
                ppsData = nalData
            }
        case 0...31:
            decodeVideoNALUnit(nalData)
        default:
            break
        }
    }

    private func decodeVideoNALUnit(_ nalData: Data) {
        guard let session = decompressionSession,
              let fmtDesc = formatDescription
        else { return }

        // Wrap NAL in AVCC/HVCC format (4-byte big-endian length prefix)
        let nalLength = UInt32(nalData.count)
        var lengthBE = nalLength.bigEndian
        let avccCount = 4 + nalData.count

        // Create block buffer with owned memory
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil,
            memoryBlock: nil,
            blockLength: avccCount,
            blockAllocator: nil,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avccCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        ) == noErr, let blockBuffer else { return }

        // Copy length prefix + NAL data into block buffer
        _ = withUnsafeBytes(of: &lengthBE) { ptr in
            CMBlockBufferReplaceDataBytes(
                with: ptr.baseAddress!, blockBuffer: blockBuffer,
                offsetIntoDestination: 0, dataLength: 4
            )
        }
        _ = nalData.withUnsafeBytes { ptr in
            CMBlockBufferReplaceDataBytes(
                with: ptr.baseAddress!, blockBuffer: blockBuffer,
                offsetIntoDestination: 4, dataLength: nalData.count
            )
        }

        // Create sample buffer
        var sampleBuffer: CMSampleBuffer?
        var sampleSize = avccCount
        guard CMSampleBufferCreateReady(
            allocator: nil,
            dataBuffer: blockBuffer,
            formatDescription: fmtDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer else { return }

        // Decode synchronously; lock satisfies @Sendable requirement on the callback
        let decodedImage = OSAllocatedUnfairLock<UIImage?>(initialState: nil)
        var flagsOut: VTDecodeInfoFlags = []
        VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: &flagsOut
        ) { status, _, imageBuffer, _, _ in
            guard status == noErr, let pixelBuffer = imageBuffer else { return }
            decodedImage.withLock { $0 = pixelBufferToUIImage(pixelBuffer) }
        }

        if let image = decodedImage.withLock({ $0 }) {
            currentFrame = image
        }
    }

    // MARK: - RTSP Streaming

    private func performRTSPStreaming(
        configuration: RTSPStreamConfiguration,
        connection: NWConnection
    ) async {
        var readBuffer = Data()
        var cseq = 0

        let baseURL = configuration.requestURL
        let username = configuration.username
        let password = configuration.password
        let hasCredentials = !username.isEmpty || !password.isEmpty

        // Digest auth state
        var digestRealm = ""
        var digestNonce = ""
        var digestQOP: String?
        var digestOpaque: String?
        var digestAlgorithm = "MD5"
        var digestNonceCount = 0
        var useDigestAuth = false

        // --- Buffered I/O ---

        func fillBuffer() async throws {
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
                    if let error { cont.resume(throwing: error) }
                    else if let data, !data.isEmpty { cont.resume(returning: data) }
                    else { cont.resume(throwing: NWError.posix(.ECONNRESET)) }
                }
            }
            readBuffer.append(chunk)
        }

        func readExactly(_ count: Int) async throws -> Data {
            while readBuffer.count < count {
                try await fillBuffer()
            }
            let result = Data(readBuffer.prefix(count))
            readBuffer.removeFirst(count)
            return result
        }

        /// Read RTSP text response, skipping any interleaved $ frames or stray CR/LF
        func readRTSPResponseHeader() async throws -> Data {
            // Skip interleaved data before the RTSP text response
            while true {
                while readBuffer.isEmpty {
                    try await fillBuffer()
                }
                let first = readBuffer[readBuffer.startIndex]
                if first == 0x24 { // '$' interleaved frame
                    while readBuffer.count < 4 {
                        try await fillBuffer()
                    }
                    let len = Int(UInt16(readBuffer[readBuffer.startIndex + 2]) << 8
                                | UInt16(readBuffer[readBuffer.startIndex + 3]))
                    let total = 4 + len
                    while readBuffer.count < total {
                        try await fillBuffer()
                    }
                    readBuffer.removeFirst(total)
                } else if first == 0x0D || first == 0x0A {
                    readBuffer.removeFirst(1)
                } else {
                    break
                }
            }

            // Read until \r\n\r\n
            let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
            while true {
                if let range = readBuffer.range(of: delimiter) {
                    let end = range.upperBound
                    let result = Data(readBuffer[readBuffer.startIndex..<end])
                    readBuffer.removeFirst(result.count)
                    return result
                }
                try await fillBuffer()
            }
        }

        // --- Auth helpers ---

        func md5Hex(_ string: String) -> String {
            let digest = Insecure.MD5.hash(data: Data(string.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }

        func authenticationParameter(_ name: String, in challenge: String) -> String? {
            if let quotedRange = challenge.range(
                of: "\(name)=\"",
                options: .caseInsensitive
            ) {
                let remainder = challenge[quotedRange.upperBound...]
                guard let end = remainder.firstIndex(of: "\"") else { return nil }
                return String(remainder[..<end])
            }

            guard let range = challenge.range(
                of: "\(name)=",
                options: .caseInsensitive
            ) else { return nil }
            return challenge[range.upperBound...]
                .prefix { $0 != "," && !$0.isWhitespace }
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func buildAuthHeader(method: String, url: String) -> String {
            guard useDigestAuth else {
                return "Basic \(Data("\(username):\(password)".utf8).base64EncodedString())"
            }

            digestNonceCount += 1
            let nonceCount = String(format: "%08x", digestNonceCount)
            let clientNonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            let initialHA1 = md5Hex("\(username):\(digestRealm):\(password)")
            let ha1 = digestAlgorithm.caseInsensitiveCompare("MD5-sess") == .orderedSame
                ? md5Hex("\(initialHA1):\(digestNonce):\(clientNonce)")
                : initialHA1
            let ha2 = md5Hex("\(method):\(url)")
            let response = if let digestQOP {
                md5Hex("\(ha1):\(digestNonce):\(nonceCount):\(clientNonce):\(digestQOP):\(ha2)")
            } else {
                md5Hex("\(ha1):\(digestNonce):\(ha2)")
            }

            var fields = [
                "username=\"\(username)\"",
                "realm=\"\(digestRealm)\"",
                "nonce=\"\(digestNonce)\"",
                "uri=\"\(url)\"",
                "response=\"\(response)\"",
                "algorithm=\(digestAlgorithm)",
            ]
            if let digestQOP {
                fields.append("qop=\(digestQOP)")
                fields.append("nc=\(nonceCount)")
                fields.append("cnonce=\"\(clientNonce)\"")
            }
            if let digestOpaque {
                fields.append("opaque=\"\(digestOpaque)\"")
            }
            return "Digest " + fields.joined(separator: ", ")
        }

        func parseWWWAuthenticate(_ value: String) {
            guard value.range(of: "Digest", options: [.anchored, .caseInsensitive]) != nil else {
                useDigestAuth = false
                return
            }

            useDigestAuth = true
            digestRealm = authenticationParameter("realm", in: value) ?? ""
            digestNonce = authenticationParameter("nonce", in: value) ?? ""
            digestOpaque = authenticationParameter("opaque", in: value)
            digestAlgorithm = authenticationParameter("algorithm", in: value) ?? "MD5"
            if let qopList = authenticationParameter("qop", in: value) {
                digestQOP = qopList
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                    .first(where: { $0 == "auth" })
            } else {
                digestQOP = nil
            }
            appLog(.info, category: logCategory, "Digest auth: realm=\(digestRealm), qop=\(digestQOP ?? "none")")
        }

        // --- RTSP request/response ---

        func sendRTSP(
            method: String,
            url: String,
            extraHeaders: [(String, String)] = [],
            includeAuth: Bool = true
        ) async throws -> (status: Int, headers: [String: String], body: String) {
            cseq += 1
            var req = "\(method) \(url) RTSP/1.0\r\n"
            req += "CSeq: \(cseq)\r\n"
            if includeAuth, hasCredentials {
                req += "Authorization: \(buildAuthHeader(method: method, url: url))\r\n"
            }
            req += "User-Agent: PandaBeFree/1.0\r\n"
            for (key, value) in extraHeaders {
                req += "\(key): \(value)\r\n"
            }
            req += "\r\n"

            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                connection.send(content: Data(req.utf8), completion: .contentProcessed { error in
                    if let error { cont.resume(throwing: error) }
                    else { cont.resume() }
                })
            }

            let headerData = try await readRTSPResponseHeader()
            let headerStr = String(data: headerData, encoding: .ascii) ?? ""
            let lines = headerStr.components(separatedBy: "\r\n")

            let statusCode: Int = {
                let parts = lines[0].split(separator: " ", maxSplits: 2)
                return parts.count >= 2 ? Int(parts[1]) ?? 0 : 0
            }()

            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    let key = line[line.startIndex..<colon]
                        .trimmingCharacters(in: .whitespaces)
                        .lowercased()
                    let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[key] = value
                }
            }

            var body = ""
            if let cl = headers["content-length"], let length = Int(cl), length > 0 {
                let bodyData = try await readExactly(length)
                body = String(data: bodyData, encoding: .utf8) ?? ""
            }

            appLog(.info, category: logCategory, "RTSP \(method) → \(statusCode)")
            return (statusCode, headers, body)
        }

        func sendKeepalive(sessionId: String) async throws {
            cseq += 1
            var request = "OPTIONS \(baseURL) RTSP/1.0\r\n"
            request += "CSeq: \(cseq)\r\n"
            request += "Session: \(sessionId)\r\n"
            if hasCredentials {
                request += "Authorization: \(buildAuthHeader(method: "OPTIONS", url: baseURL))\r\n"
            }
            request += "User-Agent: PandaBeFree/1.0\r\n\r\n"

            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                connection.send(content: Data(request.utf8), completion: .contentProcessed { error in
                    if let error { cont.resume(throwing: error) }
                    else { cont.resume() }
                })
            }
        }

        // --- Main RTSP flow ---

        do {
            // 1. DESCRIBE without auth to get challenge
            let challenge = try await sendRTSP(
                method: "DESCRIBE", url: baseURL,
                extraHeaders: [("Accept", "application/sdp")],
                includeAuth: false
            )

            var desc = challenge
            if challenge.status == 401 {
                if let wwwAuth = challenge.headers["www-authenticate"] {
                    parseWWWAuthenticate(wwwAuth)
                }
                appLog(.info, category: logCategory, "Got 401, retrying with \(useDigestAuth ? "Digest" : "Basic") auth")
                desc = try await sendRTSP(
                    method: "DESCRIBE", url: baseURL,
                    extraHeaders: [("Accept", "application/sdp")]
                )
            }

            guard desc.status == 200 else {
                connectionState = .error(
                    desc.status == 401
                        ? String(localized: "Authentication failed. Check the stream credentials.")
                        : String(localized: "RTSP DESCRIBE failed (status \(desc.status))")
                )
                return
            }

            appLog(.info, category: logCategory, "SDP response:\n\(desc.body)")

            // Parse SDP for the video track URL and optional SPS/PPS.
            // Content-Base is the authoritative base for relative control URLs.
            let presentationURL = desc.headers["content-base"]
                ?? desc.headers["content-location"]
                ?? baseURL
            var trackURL = baseURL
            var spropVPS: Data?
            var spropSPS: Data?
            var spropPPS: Data?
            var advertisedVideoCodec: String?
            let sdpLines = desc.body.components(separatedBy: "\n")
            var inVideoSection = false
            var foundVideoControl = false

            for line in sdpLines {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("m=") {
                    inVideoSection = trimmed.hasPrefix("m=video")
                    continue
                }
                guard inVideoSection else { continue }

                if trimmed.hasPrefix("a=rtpmap:"),
                   let separator = trimmed.firstIndex(of: " ")
                {
                    advertisedVideoCodec = trimmed[trimmed.index(after: separator)...]
                        .split(separator: "/", maxSplits: 1)
                        .first
                        .map { String($0).uppercased() }
                }

                if !foundVideoControl, trimmed.hasPrefix("a=control:") {
                    let control = String(trimmed.dropFirst("a=control:".count))
                    if control.hasPrefix("rtsp://") || control.hasPrefix("rtsps://") {
                        trackURL = control
                        foundVideoControl = true
                    } else if control != "*" {
                        trackURL = presentationURL.hasSuffix("/")
                            ? presentationURL + control
                            : presentationURL + "/" + control
                        foundVideoControl = true
                    }
                }

                if trimmed.hasPrefix("a=fmtp:") {
                    if let spropRange = trimmed.range(
                        of: "sprop-parameter-sets=",
                        options: .caseInsensitive
                    ) {
                        let spropStr = String(trimmed[spropRange.upperBound...])
                            .components(separatedBy: ";").first ?? ""
                        let params = spropStr.components(separatedBy: ",")
                        if params.count >= 2 {
                            spropSPS = Data(base64Encoded: params[0])
                            spropPPS = Data(base64Encoded: params[1])
                        }
                    }

                    func parameterSet(named name: String) -> Data? {
                        guard let range = trimmed.range(
                            of: "\(name)=",
                            options: .caseInsensitive
                        ) else { return nil }
                        let value = trimmed[range.upperBound...]
                            .prefix { $0 != ";" }
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        return Data(base64Encoded: value)
                    }

                    spropVPS = parameterSet(named: "sprop-vps") ?? spropVPS
                    spropSPS = parameterSet(named: "sprop-sps") ?? spropSPS
                    spropPPS = parameterSet(named: "sprop-pps") ?? spropPPS
                }
            }

            switch advertisedVideoCodec {
            case "H265", "HEVC":
                videoCodec = .h265
            case "H264", nil:
                videoCodec = .h264
            case let codec?:
                appLog(.error, category: logCategory, "Unsupported RTSP video codec: \(codec)")
                connectionState = .error(
                    String(localized: "The RTSP stream uses an unsupported video codec: \(codec).")
                )
                return
            }

            // 2. SETUP
            let setup = try await sendRTSP(
                method: "SETUP", url: trackURL,
                extraHeaders: [("Transport", "RTP/AVP/TCP;unicast;interleaved=0-1")]
            )
            guard setup.status == 200 else {
                connectionState = .error(String(localized: "RTSP SETUP failed (status \(setup.status))"))
                return
            }

            let sessionParts = setup.headers["session"]?.components(separatedBy: ";") ?? []
            let sessionId = sessionParts.first?.trimmingCharacters(in: .whitespaces) ?? ""
            let sessionTimeout = sessionParts.dropFirst().compactMap { part -> TimeInterval? in
                let parameter = part.trimmingCharacters(in: .whitespaces).lowercased()
                guard parameter.hasPrefix("timeout=") else { return nil }
                return TimeInterval(parameter.dropFirst("timeout=".count))
            }.first ?? 60
            let keepaliveInterval = max(1, min(sessionTimeout / 2, 20))
            let rtpChannel: UInt8 = {
                guard let transport = setup.headers["transport"],
                      let range = transport.range(of: "interleaved=", options: .caseInsensitive)
                else { return 0 }
                let value = transport[range.upperBound...].prefix { $0.isNumber }
                return UInt8(value) ?? 0
            }()
            appLog(.info, category: logCategory, "RTSP session: \(sessionId), RTP channel: \(rtpChannel)")

            // 3. PLAY
            let play = try await sendRTSP(
                method: "PLAY", url: baseURL,
                extraHeaders: [("Session", sessionId), ("Range", "npt=0.000-")]
            )
            guard play.status == 200 else {
                connectionState = .error(String(localized: "RTSP PLAY failed (status \(play.status))"))
                return
            }

            guard !Task.isCancelled, self.connection === connection else { return }
            let codecName = videoCodec == .h265 ? "H.265" : "H.264"
            appLog(.info, category: logCategory, "RTSP PLAY started — receiving \(codecName) frames")
            rtspStreamStartedAt = .now
            connectionState = .streaming

            switch videoCodec {
            case .h264:
                if let sps = spropSPS, let pps = spropPPS {
                    configureDecoder(sps: sps, pps: pps)
                }
            case .h265:
                if let vps = spropVPS, let sps = spropSPS, let pps = spropPPS {
                    configureHEVCDecoder(vps: vps, sps: sps, pps: pps)
                }
            }

            // 4. RTP receive loop
            var h264Assembler = H264NALAssembler()
            var h265Assembler = H265NALAssembler()
            var nextKeepalive = Date.now.addingTimeInterval(keepaliveInterval)

            while !Task.isCancelled {
                if !sessionId.isEmpty, Date.now >= nextKeepalive {
                    try await sendKeepalive(sessionId: sessionId)
                    nextKeepalive = Date.now.addingTimeInterval(keepaliveInterval)
                }

                // RTP frames and RTSP keepalive responses share this connection.
                while true {
                    while readBuffer.isEmpty {
                        try await fillBuffer()
                    }
                    let firstByte = readBuffer[readBuffer.startIndex]
                    if firstByte == 0x24 { break }
                    if firstByte == 0x52 { // 'R' in RTSP/1.0
                        let response = try await readRTSPResponseHeader()
                        let header = String(data: response, encoding: .ascii) ?? ""
                        if let lengthLine = header.components(separatedBy: "\r\n")
                            .first(where: { $0.lowercased().hasPrefix("content-length:") }),
                           let length = Int(lengthLine.dropFirst("content-length:".count)
                            .trimmingCharacters(in: .whitespaces)), length > 0 {
                            _ = try await readExactly(length)
                        }
                    } else {
                        readBuffer.removeFirst(1)
                    }
                }

                let header = try await readExactly(4)
                let channel = header[1]
                let length = Int(UInt16(header[2]) << 8 | UInt16(header[3]))
                guard length > 0 else { continue }

                let packet = try await readExactly(length)
                guard channel == rtpChannel, packet.count >= 12,
                      packet[0] >> 6 == 2
                else { continue }

                // Parse the complete RTP header, including optional CSRC,
                // extension and padding fields used by many IP cameras.
                let rtpMarkerBit = (packet[1] & 0x80) != 0
                let hasPadding = (packet[0] & 0x20) != 0
                let hasExtension = (packet[0] & 0x10) != 0
                let csrcCount = Int(packet[0] & 0x0F)
                var payloadStart = 12 + csrcCount * 4
                guard packet.count >= payloadStart else { continue }

                if hasExtension {
                    guard packet.count >= payloadStart + 4 else { continue }
                    let extensionWords = Int(UInt16(packet[payloadStart + 2]) << 8
                                             | UInt16(packet[payloadStart + 3]))
                    payloadStart += 4 + extensionWords * 4
                }

                var payloadEnd = packet.count
                if hasPadding {
                    guard let paddingByte = packet.last else { continue }
                    let paddingLength = Int(paddingByte)
                    guard paddingLength > 0, paddingLength <= payloadEnd - payloadStart else { continue }
                    payloadEnd -= paddingLength
                }
                guard payloadEnd > payloadStart else { continue }

                let rtpPayload = Data(packet[payloadStart..<payloadEnd])

                let nalUnits = switch videoCodec {
                case .h264:
                    h264Assembler.processRTPPayload(rtpPayload, markerBit: rtpMarkerBit)
                case .h265:
                    h265Assembler.processRTPPayload(rtpPayload, markerBit: rtpMarkerBit)
                }
                for nalUnit in nalUnits {
                    decodeNALUnit(nalUnit)
                }
            }

        } catch {
            if !Task.isCancelled {
                scheduleRTSPReconnect(
                    configuration: configuration,
                    connection: connection,
                    reason: error.localizedDescription
                )
            }
        }
    }
}

// MARK: - CVPixelBuffer → UIImage

private func pixelBufferToUIImage(_ pixelBuffer: CVPixelBuffer) -> UIImage? {
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

    guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
    let width = CVPixelBufferGetWidth(pixelBuffer)
    let height = CVPixelBufferGetHeight(pixelBuffer)
    let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
    let colorSpace = CGColorSpaceCreateDeviceRGB()

    guard let ctx = CGContext(
        data: baseAddress,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: colorSpace,
        bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
    ) else { return nil }

    guard let cgImage = ctx.makeImage() else { return nil }
    return UIImage(cgImage: cgImage)
}

// MARK: - H.264 RTP Depacketization (RFC 6184)

private struct H264NALAssembler {
    private var fuBuffer = Data()
    private var fuNRI: UInt8 = 0
    private var fuNALType: UInt8 = 0

    mutating func processRTPPayload(_ payload: Data, markerBit _: Bool) -> [Data] {
        guard !payload.isEmpty else { return [] }

        let firstByte = payload[payload.startIndex]
        let nalType = firstByte & 0x1F

        switch nalType {
        case 1...23:
            // Single NAL Unit Packet
            return [payload]

        case 24: // STAP-A
            var nals: [Data] = []
            var offset = payload.startIndex + 1
            while offset + 2 <= payload.endIndex {
                let nalLen = Int(UInt16(payload[offset]) << 8 | UInt16(payload[offset + 1]))
                offset += 2
                guard offset + nalLen <= payload.endIndex else { break }
                nals.append(Data(payload[offset..<(offset + nalLen)]))
                offset += nalLen
            }
            return nals

        case 28: // FU-A (fragmented NAL)
            guard payload.count >= 2 else { return [] }
            let fuHeader = payload[payload.startIndex + 1]
            let startBit = (fuHeader & 0x80) != 0
            let endBit = (fuHeader & 0x40) != 0
            let origNALType = fuHeader & 0x1F

            if startBit {
                fuBuffer.removeAll(keepingCapacity: true)
                fuNRI = firstByte & 0xE0
                fuNALType = origNALType
                // Reconstruct NAL header byte
                fuBuffer.append(fuNRI | fuNALType)
                fuBuffer.append(contentsOf: payload[(payload.startIndex + 2)...])
            } else {
                fuBuffer.append(contentsOf: payload[(payload.startIndex + 2)...])
            }

            if endBit {
                let nal = fuBuffer
                fuBuffer.removeAll(keepingCapacity: true)
                return [nal]
            }
            return []

        default:
            return []
        }
    }
}

// MARK: - H.265 RTP Depacketization (RFC 7798)

private struct H265NALAssembler {
    private var fuBuffer = Data()

    mutating func processRTPPayload(_ payload: Data, markerBit _: Bool) -> [Data] {
        guard payload.count >= 2 else { return [] }

        let firstIndex = payload.startIndex
        let nalType = (payload[firstIndex] >> 1) & 0x3F

        switch nalType {
        case 0...47:
            return [payload]

        case 48: // Aggregation Packet (AP)
            var nalUnits: [Data] = []
            var offset = firstIndex + 2
            while offset + 2 <= payload.endIndex {
                let nalLength = Int(UInt16(payload[offset]) << 8
                                    | UInt16(payload[offset + 1]))
                offset += 2
                guard nalLength > 0, offset + nalLength <= payload.endIndex else { break }
                nalUnits.append(Data(payload[offset..<(offset + nalLength)]))
                offset += nalLength
            }
            return nalUnits

        case 49: // Fragmentation Unit (FU)
            guard payload.count >= 3 else { return [] }
            let fuHeader = payload[firstIndex + 2]
            let isStart = (fuHeader & 0x80) != 0
            let isEnd = (fuHeader & 0x40) != 0
            let originalNALType = fuHeader & 0x3F

            if isStart {
                fuBuffer.removeAll(keepingCapacity: true)
                let reconstructedFirstByte = (payload[firstIndex] & 0x81)
                    | (originalNALType << 1)
                fuBuffer.append(reconstructedFirstByte)
                fuBuffer.append(payload[firstIndex + 1])
                fuBuffer.append(contentsOf: payload[(firstIndex + 3)...])
            } else {
                guard !fuBuffer.isEmpty else { return [] }
                fuBuffer.append(contentsOf: payload[(firstIndex + 3)...])
            }

            if isEnd {
                let nalUnit = fuBuffer
                fuBuffer.removeAll(keepingCapacity: true)
                return [nalUnit]
            }
            return []

        default:
            return []
        }
    }
}
