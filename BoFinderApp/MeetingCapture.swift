import AppKit
@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import Darwin

// MARK: - Core Audio System Process Tap (No Screen Recording Permission Needed)

/// Captures system playback audio via Core Audio Process Tap (macOS 14.2+ / 26+).
/// Excludes DeskSide's own PID so playing back meeting clips never loops into live transcription.
final class MeetingSystemAudioTap {
    var onAudio: ((AVAudioPCMBuffer) -> Void)?
    var onError: ((String) -> Void)?

    private var audioUnit: AudioUnit?
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var clientFormat: AVAudioFormat?
    private var monoFormat: AVAudioFormat?
    private var renderBuffer: AVAudioPCMBuffer?

    static func defaultOutputDevice() -> AudioObjectID? {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &device)
        return (status == noErr && device != kAudioObjectUnknown) ? device : nil
    }

    static func ownProcessObject() -> AudioObjectID? {
        var pid = getpid()
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            UInt32(MemoryLayout<pid_t>.size),
            &pid,
            &size,
            &obj
        )
        return (status == noErr && obj != kAudioObjectUnknown) ? obj : nil
    }

    private static func defaultOutputUID() -> String? {
        guard let device = defaultOutputDevice() else { return nil }
        var unmanagedUID: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &unmanagedUID)
        guard status == noErr, let cfStr = unmanagedUID?.takeRetainedValue() else { return nil }
        return cfStr as String
    }

    private func fail(_ message: String) -> MeetingFailure {
        stop()
        return .message(message)
    }

    func start() throws {
        stop()

        let excluded = Self.ownProcessObject().map { [$0] } ?? []
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        desc.name = "DeskSide Meeting Tap"
        desc.isPrivate = true

        var tap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(desc, &tap)
        guard status == noErr else {
            throw fail("无法建立系统音频采集（\(status)），请在「系统设置 → 隐私与安全性 → 系统音频录制」中允许 DeskSide。")
        }
        tapID = tap

        guard let outputUID = Self.defaultOutputUID() else {
            throw fail("找不到默认音频输出设备，请检查扬声器或耳机连接。")
        }

        let aggregateUID = "com.bofinder.app.tap.\(UUID().uuidString)"
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "DeskSide Audio Tap",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: desc.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &agg)
        guard status == noErr else {
            throw fail("无法创建系统音频聚合设备（\(status)）。")
        }
        aggregateID = agg

        var component = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let found = AudioComponentFindNext(nil, &component) else {
            throw fail("找不到系统 HAL 音频组件。")
        }
        var unit: AudioUnit?
        status = AudioComponentInstanceNew(found, &unit)
        guard status == noErr, let unit else {
            throw fail("无法初始化系统音频单元（\(status)）。")
        }
        audioUnit = unit

        var disableOutput: UInt32 = 0
        AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &disableOutput, UInt32(MemoryLayout<UInt32>.size))
        var enableInput: UInt32 = 1
        AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &enableInput, UInt32(MemoryLayout<UInt32>.size))

        var device = aggregateID
        status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, UInt32(MemoryLayout<AudioObjectID>.size))
        guard status == noErr else {
            throw fail("无法绑定系统音频设备（\(status)）。")
        }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        guard let clientFormat = AVAudioFormat(streamDescription: &asbd) else {
            throw fail("无法创建系统音频格式。")
        }
        self.clientFormat = clientFormat
        self.monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        self.renderBuffer = AVAudioPCMBuffer(pcmFormat: clientFormat, frameCapacity: 4096)

        status = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &asbd, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        guard status == noErr else {
            throw fail("无法配置系统音频流格式（\(status)）。")
        }

        var callback = AURenderCallbackStruct(
            inputProc: { refCon, _, timestamp, bus, frames, _ in
                let tap = Unmanaged<MeetingSystemAudioTap>.fromOpaque(refCon).takeUnretainedValue()
                return tap.render(timestamp: timestamp, bus: bus, frames: frames)
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        guard status == noErr else {
            throw fail("无法注册系统音频采集回调（\(status)）。")
        }

        status = AudioUnitInitialize(unit)
        guard status == noErr else {
            throw fail("系统音频初始化失败（\(status)），请检查系统音频录制权限。")
        }
        status = AudioOutputUnitStart(unit)
        guard status == noErr else {
            throw fail("系统音频启动失败（\(status)），请在系统设置中允许系统音频录制。")
        }
    }

    private func render(timestamp: UnsafePointer<AudioTimeStamp>, bus: UInt32, frames: UInt32) -> OSStatus {
        guard frames > 0, let unit = audioUnit, let clientFormat else { return noErr }
        var pcm = renderBuffer
        if pcm == nil || pcm!.frameCapacity < frames {
            pcm = AVAudioPCMBuffer(pcmFormat: clientFormat, frameCapacity: frames)
            renderBuffer = pcm
        }
        guard let pcm else { return noErr }
        pcm.frameLength = frames
        var flags = AudioUnitRenderActionFlags()
        let status = AudioUnitRender(unit, &flags, timestamp, bus, frames, pcm.mutableAudioBufferList)
        guard status == noErr else { return status }

        guard let monoFormat,
              let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: frames),
              let src = pcm.floatChannelData,
              let dst = mono.floatChannelData else {
            return noErr
        }
        mono.frameLength = frames
        let n = Int(frames)
        if pcm.format.channelCount >= 2 {
            for i in 0..<n {
                dst[0][i] = (src[0][i] + src[1][i]) * 0.5
            }
        } else {
            memcpy(dst[0], src[0], n * MemoryLayout<Float>.size)
        }
        onAudio?(mono)
        return noErr
    }

    func stop() {
        if let unit = audioUnit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        audioUnit = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        aggregateID = kAudioObjectUnknown
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        tapID = kAudioObjectUnknown
        clientFormat = nil
        monoFormat = nil
        renderBuffer = nil
    }

    deinit { stop() }
}

// MARK: - Dual-Source Audio Capture (Microphone + System Audio)

/// Both sources are serialized onto one queue; in-memory PCM buffers stream directly to live speech
/// while completed WAV segments are persisted to disk for timestamp playback and recovery.
final class MeetingCapture: NSObject, @unchecked Sendable, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let queue = DispatchQueue(label: "deskside.meeting.audio", qos: .userInitiated)
    private let controlQueue = DispatchQueue(label: "deskside.meeting.capture-control")
    private var converters: [String: AVAudioConverter] = [:]
    private var systemTap: MeetingSystemAudioTap?
    private var microphone: AVCaptureSession?
    private var directory: URL?
    private var began = ProcessInfo.processInfo.systemUptime
    private var accepting = false
    private var chunkSamples = 16000
    private var buffers: [String: [Int16]] = [:]
    private var offsets: [String: Double] = [:]

    /// Direct zero-disk-latency PCM callback invoked on `queue` for live Apple SpeechAnalyzer.
    var onPCMBuffer: ((String, AVAudioPCMBuffer) -> Void)?
    var onChunk: ((MeetingAudioChunk) -> Void)?
    var onFailure: ((String) -> Void)?

    static var inputDevices: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        ).devices
    }

    func start(directory: URL, config: MeetingConfiguration, system: Bool) async throws {
        guard config.microphone != "off" || system else {
            throw MeetingFailure.message("请至少开启一个录音音源。")
        }
        if config.microphone != "off" {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            guard granted else {
                throw MeetingFailure.message("麦克风未获授权，请在系统设置中允许 DeskSide 使用麦克风。")
            }
        }
        self.directory = directory
        if config.transcription == "local" && config.liveEngine == "apple" {
            // In-memory PCM feeds Apple Speech directly; 10s disk chunks keep playback smooth with 90% fewer files.
            chunkSamples = 160_000
        } else {
            chunkSamples = config.transcription == "local" ? 16_000 : 48_000
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        began = ProcessInfo.processInfo.systemUptime
        accepting = true

        do {
            if system {
                let tap = MeetingSystemAudioTap()
                tap.onAudio = { [weak self] mono in
                    self?.queue.async {
                        self?.consumePCM(mono, source: "system")
                    }
                }
                try tap.start()
                systemTap = tap
            }
            if config.microphone != "off" {
                let device = config.microphone == "default"
                    ? AVCaptureDevice.default(for: .audio)
                    : Self.inputDevices.first { $0.uniqueID == config.microphone }
                guard let device else {
                    throw MeetingFailure.message("所选麦克风不可用，请重新选择输入设备。")
                }
                let session = AVCaptureSession()
                let input = try AVCaptureDeviceInput(device: device)
                let output = AVCaptureAudioDataOutput()
                guard session.canAddInput(input), session.canAddOutput(output) else {
                    throw MeetingFailure.message("无法建立麦克风录音会话。")
                }
                session.addInput(input)
                session.addOutput(output)
                output.setSampleBufferDelegate(self, queue: queue)
                microphone = session
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    controlQueue.async {
                        session.startRunning()
                        continuation.resume()
                    }
                }
            }
        } catch {
            await stop()
            throw error
        }
    }

    func pause(_ paused: Bool) {
        queue.async {
            self.accepting = !paused
            if paused { self.flushAll() }
        }
    }

#if MEETING_UNIT_TESTS
    func prepareForTesting(directory: URL, chunkSamples: Int = 16_000) {
        self.directory = directory
        self.chunkSamples = chunkSamples
        self.began = ProcessInfo.processInfo.systemUptime
        self.accepting = true
    }
#endif

    func stop() async {
        systemTap?.stop()
        systemTap = nil
        if let session = microphone {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                controlQueue.async {
                    session.stopRunning()
                    continuation.resume()
                }
            }
            microphone = nil
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.accepting = false
                self.flushAll()
                self.converters.removeAll()
                continuation.resume()
            }
        }
    }

    /// Decodes any Linear PCM `CMSampleBuffer` (including layoutless >2ch virtual devices such as 6ch BoomAudio)
    /// into a mono Float32 `AVAudioPCMBuffer` at the source sample rate, avoiding Apple's non-nullable
    /// `AVAudioFormat(cmAudioFormatDescription:)` crash and `AVAudioConverter` multi-channel silent `channelMap`.
    static func extractMonoFloatPCM(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return nil }
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0, frameCount <= Int(AVAudioFrameCount.max),
              let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(description) else {
            return nil
        }
        let asbd = asbdPtr.pointee
        let channels = Int(asbd.mChannelsPerFrame)
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mSampleRate.isFinite, asbd.mSampleRate >= 8_000, asbd.mSampleRate <= 384_000,
              channels >= 1, channels <= 64 else {
            return nil
        }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let isAlignedHigh = (asbd.mFormatFlags & kAudioFormatFlagIsAlignedHigh) != 0
        let bitsPerChannel = Int(asbd.mBitsPerChannel)

        let supportedFormat: Bool
        if isFloat {
            supportedFormat = (bitsPerChannel == 32 || bitsPerChannel == 64)
        } else if isSignedInt {
            supportedFormat = (bitsPerChannel == 16 || bitsPerChannel == 24 || bitsPerChannel == 32)
        } else {
            supportedFormat = (bitsPerChannel == 8)
        }
        guard supportedFormat else { return nil }

        var listSize = 0
        let sizeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &listSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: nil
        )
        guard sizeStatus == noErr, listSize >= MemoryLayout<AudioBufferList>.size else { return nil }

        let rawList = UnsafeMutableRawPointer.allocate(
            byteCount: listSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawList.deallocate() }
        let ablPtr = rawList.bindMemory(to: AudioBufferList.self, capacity: 1)

        var blockBuffer: CMBlockBuffer?
        let fetchStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: listSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard fetchStatus == noErr else { return nil }

        guard let monoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: asbd.mSampleRate,
            channels: 1,
            interleaved: false
        ),
        let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(frameCount)),
        let dst = mono.floatChannelData?[0] else {
            return nil
        }

        let decoded: Bool = withExtendedLifetime(blockBuffer) {
            let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
            let bufferCount = buffers.count
            guard bufferCount > 0 else { return false }

            let gain: Float
            if channels == 1 {
                gain = 1.0
            } else if channels == 2 {
                gain = 0.5
            } else {
                gain = 1.0 / Float(channels).squareRoot()
            }

            func readSample(_ base: UnsafeRawPointer, byteOffset: Int, strideBytes: Int) -> Float {
                if isFloat {
                    if bitsPerChannel == 32 && strideBytes >= 4 {
                        var bits = base.loadUnaligned(fromByteOffset: byteOffset, as: UInt32.self)
                        if isBigEndian { bits = UInt32(bigEndian: bits) }
                        let v = Float(bitPattern: bits)
                        return v.isFinite ? v : 0
                    } else if bitsPerChannel == 64 && strideBytes >= 8 {
                        var bits = base.loadUnaligned(fromByteOffset: byteOffset, as: UInt64.self)
                        if isBigEndian { bits = UInt64(bigEndian: bits) }
                        let v = Double(bitPattern: bits)
                        return v.isFinite ? Float(v) : 0
                    }
                    return 0
                }
                if isSignedInt {
                    if bitsPerChannel == 16 && strideBytes >= 2 {
                        var raw = base.loadUnaligned(fromByteOffset: byteOffset, as: Int16.self)
                        if isBigEndian { raw = Int16(bigEndian: raw) }
                        return Float(raw) / 32768.0
                    } else if bitsPerChannel == 32 && strideBytes >= 4 {
                        var raw = base.loadUnaligned(fromByteOffset: byteOffset, as: Int32.self)
                        if isBigEndian { raw = Int32(bigEndian: raw) }
                        return Float(Double(raw) / 2147483648.0)
                    } else if bitsPerChannel == 24 && strideBytes == 3 {
                        let b0 = Int32(base.load(fromByteOffset: byteOffset, as: UInt8.self))
                        let b1 = Int32(base.load(fromByteOffset: byteOffset + 1, as: UInt8.self))
                        let b2 = Int32(base.load(fromByteOffset: byteOffset + 2, as: UInt8.self))
                        let unsigned24 = isBigEndian
                            ? ((b0 << 16) | (b1 << 8) | b2)
                            : ((b2 << 16) | (b1 << 8) | b0)
                        let signed24 = (unsigned24 & 0x800000) != 0 ? (unsigned24 | ~0xFFFFFF) : unsigned24
                        return Float(signed24) / 8388608.0
                    } else if bitsPerChannel == 24 && strideBytes >= 4 {
                        var raw = base.loadUnaligned(fromByteOffset: byteOffset, as: Int32.self)
                        if isBigEndian { raw = Int32(bigEndian: raw) }
                        let shifted = isAlignedHigh ? (raw >> 8) : ((raw << 8) >> 8)
                        return Float(shifted) / 8388608.0
                    }
                    return 0
                }
                if bitsPerChannel == 8 && strideBytes >= 1 {
                    let u = base.load(fromByteOffset: byteOffset, as: UInt8.self)
                    return (Float(u) - 128.0) / 128.0
                }
                return 0
            }

            let minBytesPerSample = (bitsPerChannel + 7) / 8
            let bytesPerFrame = Int(asbd.mBytesPerFrame)

            if isNonInterleaved && bufferCount >= channels {
                let sampleBytes: Int
                if bytesPerFrame >= minBytesPerSample {
                    sampleBytes = (channels > 1 && bytesPerFrame == channels * minBytesPerSample)
                        ? bytesPerFrame / channels
                        : bytesPerFrame
                } else {
                    sampleBytes = minBytesPerSample
                }
                guard sampleBytes >= minBytesPerSample else { return false }
                let (neededBytes, overflow) = frameCount.multipliedReportingOverflow(by: sampleBytes)
                guard !overflow else { return false }
                for ch in 0..<channels {
                    guard buffers[ch].mData != nil,
                          Int(buffers[ch].mDataByteSize) >= neededBytes else {
                        return false
                    }
                }
                for i in 0..<frameCount {
                    var sum: Float = 0
                    let offset = i * sampleBytes
                    for ch in 0..<channels {
                        sum += readSample(UnsafeRawPointer(buffers[ch].mData!), byteOffset: offset, strideBytes: sampleBytes)
                    }
                    dst[i] = max(-1.0, min(1.0, sum * gain))
                }
                return true
            } else {
                let frameStride = bytesPerFrame > 0 ? bytesPerFrame : channels * minBytesPerSample
                let sampleBytes = frameStride / channels
                let (neededBytes, overflow) = frameCount.multipliedReportingOverflow(by: frameStride)
                guard !overflow, sampleBytes >= minBytesPerSample, frameStride == sampleBytes * channels,
                      let data = buffers[0].mData,
                      Int(buffers[0].mDataByteSize) >= neededBytes else {
                    return false
                }
                let base = UnsafeRawPointer(data)
                for i in 0..<frameCount {
                    var sum: Float = 0
                    let frameOffset = i * frameStride
                    for ch in 0..<channels {
                        sum += readSample(base, byteOffset: frameOffset + ch * sampleBytes, strideBytes: sampleBytes)
                    }
                    dst[i] = max(-1.0, min(1.0, sum * gain))
                }
                return true
            }
        }

        guard decoded else { return nil }
        mono.frameLength = AVAudioFrameCount(frameCount)
        return mono
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard accepting, let mono = Self.extractMonoFloatPCM(from: sampleBuffer) else { return }
        consumePCM(mono, source: "mic")
    }

    private func consumePCM(_ input: AVAudioPCMBuffer, source: String) {
        guard accepting, input.frameLength > 0,
              input.format.sampleRate.isFinite, input.format.sampleRate >= 8_000, input.format.sampleRate <= 384_000,
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false) else {
            return
        }
        let output: AVAudioPCMBuffer
        if input.format == target {
            output = input
        } else {
            if converters[source]?.inputFormat != input.format {
                converters[source] = AVAudioConverter(from: input.format, to: target)
            }
            guard let converter = converters[source],
                  let converted = AVAudioPCMBuffer(
                      pcmFormat: target,
                      frameCapacity: AVAudioFrameCount(Double(input.frameLength) * 16_000 / input.format.sampleRate + 64)
                  ) else {
                return
            }
            var supplied = false
            var conversionError: NSError?
            converter.convert(to: converted, error: &conversionError) { _, status in
                if supplied { status.pointee = .noDataNow; return nil }
                supplied = true; status.pointee = .haveData; return input
            }
            guard conversionError == nil, converted.frameLength > 0 else {
                return
            }
            output = converted
        }
        guard output.frameLength > 0, let samples = output.floatChannelData?[0] else {
            return
        }

        // Deliver 16 kHz mono float buffer directly to live SpeechAnalyzer without waiting for WAV flush.
        onPCMBuffer?(source, output)

        if buffers[source, default: []].isEmpty {
            offsets[source] = max(0, ProcessInfo.processInfo.systemUptime - began - Double(output.frameLength) / 16_000)
        }
        for i in 0..<Int(output.frameLength) {
            let value = samples[i].isFinite ? samples[i] : 0
            buffers[source, default: []].append(Int16(max(-32767, min(32767, value * 32767))))
        }
        if buffers[source, default: []].count >= chunkSamples {
            flush(source)
        }
    }

    private func flushAll() {
        for key in Array(buffers.keys) {
            flush(key)
        }
    }

    private func flush(_ source: String) {
        guard let samples = buffers[source], !samples.isEmpty, let directory else { return }
        let offset = offsets[source] ?? 0
        let name = "\(source)-\(Int(offset * 1000))-\(UUID().uuidString).wav"
        var data = Data()
        func word<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        word(UInt32(36 + samples.count * 2))
        data.append(contentsOf: "WAVEfmt ".utf8)
        word(UInt32(16))
        word(UInt16(1))
        word(UInt16(1))
        word(UInt32(16_000))
        word(UInt32(32_000))
        word(UInt16(2))
        word(UInt16(16))
        data.append(contentsOf: "data".utf8)
        word(UInt32(samples.count * 2))
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        do {
            try data.write(to: directory.appendingPathComponent(name), options: .atomic)
            onChunk?(MeetingAudioChunk(
                file: name,
                start: offset,
                duration: Double(samples.count) / 16_000,
                source: source
            ))
        } catch {
            accepting = false
            onFailure?("录音写入失败，录制已中断。请检查磁盘空间和目录权限。")
        }
        buffers[source] = []
    }
}

// MARK: - Meeting Call Auto-Detector & Policy (Supports Helper Subprocesses & Muted Entry without Screen Recording)

struct MeetingAudioProcessSample: Equatable {
    var bundleID: String
    var executablePath: String
    var input: Bool
    var output: Bool

    init(bundleID: String, executablePath: String = "", input: Bool, output: Bool) {
        self.bundleID = bundleID
        self.executablePath = executablePath
        self.input = input
        self.output = output
    }
}

enum MeetingAutoRecordingPolicy {
    enum MicGate: Equatable {
        /// Microphone is authorized or turned off, or `.notDetermined` (will prompt via `AVCaptureDevice.requestAccess`).
        case proceed
        /// Microphone permission was explicitly denied/restricted in System Settings.
        case denied
    }

    static func micPermissionGate(status: AVAuthorizationStatus, microphone: String) -> MicGate {
        if microphone == "off" { return .proceed }
        switch status {
        case .authorized, .notDetermined:
            return .proceed
        case .denied, .restricted:
            return .denied
        @unknown default:
            return .proceed
        }
    }

    static func shouldAutoEnd(
        eventEnded: Bool,
        hasActiveRecording: Bool,
        autoSession: Bool,
        onlineSession: Bool,
        automaticEnabled: Bool
    ) -> Bool {
        guard eventEnded, hasActiveRecording else { return false }
        return autoSession || (onlineSession && automaticEnabled)
    }
}

/// Detects active calls across dedicated meeting apps and IM voice calls using Core Audio process objects,
/// resolving helper subprocesses via both outermost `.app` executable path and bundle-ID hierarchy.
final class MeetingDetector {
    static let dedicatedMeetingApps: Set<String> = [
        "com.tencent.meeting",
        "us.zoom.xos",
        "com.electron.lark",
        "com.bytedance.lark",
        "com.microsoft.teams2",
        "com.microsoft.teams",
    ]

    static let supportedApps: Set<String> = dedicatedMeetingApps.union([
        "com.tencent.xinWeChat",
        "com.alibaba.DingTalkMac",
    ])

    /// Minimum sustained active audio before starting a call when microphone input is active.
    static let inputStartThreshold: TimeInterval = 2.0
    /// Minimum sustained output audio before starting a dedicated meeting app joined with muted mic ("入会静音").
    static let mutedOutputStartThreshold: TimeInterval = 4.5
    /// Grace window after all call audio stops before ending (absorbs sub-second AirPods/speaker switches
    /// while ending within ~2s of clicking "离开会议").
    static let endGraceSeconds: TimeInterval = 2.0

    struct Snapshot {
        var runningBundles: Set<String>
        var ownBundle: String
        var processes: [MeetingAudioProcessSample]
    }

    private let snapshotProvider: () -> Snapshot
    private static var bundlePathCache: [String: String] = [:]
    private static let cacheLock = NSLock()

    private var inputSince: [String: TimeInterval] = [:]
    private var outputSince: [String: TimeInterval] = [:]
    private var absentSince: [String: TimeInterval] = [:]
    private var suppressed = Set<String>()
    private(set) var current: String?

    init(snapshotProvider: (() -> Snapshot)? = nil) {
        self.snapshotProvider = snapshotProvider ?? Self.liveSnapshot
    }

    func suppressCurrent() {
        if let current {
            suppressed.insert(current)
            self.current = nil
        }
    }

    static func displayName(for bundleID: String) -> String {
        switch bundleID {
        case "com.tencent.meeting": return "腾讯会议"
        case "com.tencent.xinWeChat": return "微信通话"
        case "com.electron.lark", "com.bytedance.lark": return "飞书会议"
        case "com.alibaba.DingTalkMac": return "钉钉通话"
        case "us.zoom.xos": return "Zoom 会议"
        case "com.microsoft.teams2", "com.microsoft.teams": return "Teams 会议"
        default: return "线上会议"
        }
    }

    /// Extracts the outermost `.app` bundle path from an executable path
    /// (e.g., `/Applications/TencentMeeting.app/Contents/Frameworks/.../wmexternal.app/Contents/MacOS/wmexternal`
    /// -> `/Applications/TencentMeeting.app`).
    static func outermostAppPath(forExecutablePath path: String) -> String? {
        guard !path.isEmpty, let range = path.range(of: ".app/") else { return nil }
        return String(path[..<range.upperBound].dropLast())
    }

    private static func cachedBundleID(forAppPath appPath: String) -> String? {
        cacheLock.lock()
        if let cached = bundlePathCache[appPath] {
            cacheLock.unlock()
            return cached.isEmpty ? nil : cached
        }
        cacheLock.unlock()

        let resolved = Bundle(path: appPath)?.bundleIdentifier ?? ""
        cacheLock.lock()
        bundlePathCache[appPath] = resolved
        cacheLock.unlock()
        return resolved.isEmpty ? nil : resolved
    }

    /// Walks up helper bundle IDs (`com.tencent.meeting.services.wmexternal`, `com.electron.lark.helper`)
    /// to find the parent supported app, ignoring `.accessory` helper entries in `runningApplications`.
    static func ownerBundle(
        of processBundleID: String,
        executablePath: String = "",
        running: Set<String>,
        appBundleIDResolver: (String) -> String? = cachedBundleID(forAppPath:)
    ) -> String? {
        let candidateTargets = running.intersection(supportedApps)

        // 1. Outermost `.app` container path handles helpers whose bundle ID doesn't even share a prefix
        //    with the parent app (e.g. WeChat's `com.tencent.flue.helper.plugin` or empty C++ helper bundle IDs).
        if let appPath = outermostAppPath(forExecutablePath: executablePath),
           let outerID = appBundleIDResolver(appPath),
           candidateTargets.contains(outerID) {
            return outerID
        }

        // 2. Walk dot-separated prefixes against running supported parent apps (never stopping at helper `.app`s).
        var parts = processBundleID.split(separator: ".").map(String.init)
        while !parts.isEmpty {
            let candidate = parts.joined(separator: ".")
            if candidateTargets.contains(candidate) { return candidate }
            parts.removeLast()
        }
        return nil
    }

    func poll(
        config: MeetingConfiguration,
        isRecordingOnline: Bool = false,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> (started: String?, ended: Bool) {
        var enabled: [String] = []
        if config.tencent { enabled.append("com.tencent.meeting") }
        if config.wechat { enabled.append("com.tencent.xinWeChat") }
        if config.feishu { enabled += ["com.bytedance.lark", "com.electron.lark"] }
        if config.dingtalk { enabled.append("com.alibaba.DingTalkMac") }
        if config.zoom { enabled.append("us.zoom.xos") }

        let snap = snapshotProvider()
        let audioStates = Self.mergeAudioStates(from: snap)

        var readyToStart = Set<String>()
        var stillInCall = Set<String>()
        let tracked = Set(enabled).union(suppressed).union(current.map { [$0] } ?? [])

        for bundle in tracked {
            let isRunningApp = snap.runningBundles.contains(bundle)
            let state: (input: Bool, output: Bool) = isRunningApp ? (audioStates[bundle] ?? (false, false)) : (false, false)

            let callInputActive: Bool
            let callAnyActive: Bool
            if Self.dedicatedMeetingApps.contains(bundle) {
                callInputActive = state.input
                callAnyActive = state.input || state.output
            } else {
                // Chat apps (WeChat, DingTalk): playing a voice note only runs output; a voice call runs input & output.
                callInputActive = state.input && state.output
                callAnyActive = (state.input && state.output) || (bundle == current && state.input)
            }

            if callInputActive {
                if inputSince[bundle] == nil { inputSince[bundle] = now }
            } else {
                inputSince[bundle] = nil
            }

            if callAnyActive {
                if outputSince[bundle] == nil { outputSince[bundle] = now }
                absentSince[bundle] = nil
                stillInCall.insert(bundle)

                if let t0 = inputSince[bundle], now - t0 >= Self.inputStartThreshold {
                    readyToStart.insert(bundle)
                } else if Self.dedicatedMeetingApps.contains(bundle),
                          let t0 = outputSince[bundle],
                          now - t0 >= Self.mutedOutputStartThreshold {
                    readyToStart.insert(bundle)
                }
            } else {
                outputSince[bundle] = nil
                if !isRunningApp {
                    suppressed.remove(bundle)
                    absentSince[bundle] = nil
                } else if bundle == current || suppressed.contains(bundle) {
                    if absentSince[bundle] == nil { absentSince[bundle] = now }
                    if let offSince = absentSince[bundle], now - offSince >= Self.endGraceSeconds {
                        suppressed.remove(bundle)
                    }
                } else {
                    absentSince[bundle] = nil
                }
            }
        }

        if let current, !stillInCall.contains(current) {
            if !snap.runningBundles.contains(current) {
                self.current = nil
                absentSince[current] = nil
                return (nil, true)
            }
            if let offSince = absentSince[current], now - offSince >= Self.endGraceSeconds {
                self.current = nil
                absentSince[current] = nil
                return (nil, true)
            }
        }

        if current == nil, config.automatic {
            if isRecordingOnline {
                // User already started an online recording manually; latch onto any active enabled meeting app
                // (even if previously suppressed) so hanging up the meeting auto-ends this recording too.
                if let activeCall = enabled.first(where: { readyToStart.contains($0) || stillInCall.contains($0) }) {
                    suppressed.remove(activeCall)
                    current = activeCall
                }
                return (nil, false)
            }

            if let start = enabled.first(where: { readyToStart.contains($0) && !suppressed.contains($0) }) {
                current = start
                return (start, false)
            }
        }

        return (nil, false)
    }

    private static func mergeAudioStates(from snapshot: Snapshot) -> [String: (input: Bool, output: Bool)] {
        var merged: [String: (input: Bool, output: Bool)] = [:]
        for sample in snapshot.processes where sample.input || sample.output {
            guard let owner = ownerBundle(
                of: sample.bundleID,
                executablePath: sample.executablePath,
                running: snapshot.runningBundles
            ), owner != snapshot.ownBundle else {
                continue
            }
            let prev = merged[owner] ?? (false, false)
            merged[owner] = (prev.input || sample.input, prev.output || sample.output)
        }
        return merged
    }

    static func pidExecutablePath(_ pid: pid_t) -> String {
        guard pid > 0 else { return "" }
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let len = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard len > 0 else { return "" }
        return String(cString: buf)
    }

    static func liveSnapshot() -> Snapshot {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let own = Bundle.main.bundleIdentifier ?? "com.bofinder.app"

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let systemObj = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(systemObj, &address, 0, nil, &size) == noErr, size > 0 else {
            return Snapshot(runningBundles: running, ownBundle: own, processes: [])
        }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(systemObj, &address, 0, nil, &size, &ids) == noErr else {
            return Snapshot(runningBundles: running, ownBundle: own, processes: [])
        }

        var samples: [MeetingAudioProcessSample] = []
        for obj in ids {
            var inRun: UInt32 = 0
            var outRun: UInt32 = 0
            var propLen = UInt32(MemoryLayout<UInt32>.size)

            address.mSelector = kAudioProcessPropertyIsRunningInput
            _ = AudioObjectGetPropertyData(obj, &address, 0, nil, &propLen, &inRun)
            address.mSelector = kAudioProcessPropertyIsRunningOutput
            _ = AudioObjectGetPropertyData(obj, &address, 0, nil, &propLen, &outRun)
            guard inRun != 0 || outRun != 0 else { continue }

            var pid: pid_t = 0
            var pidLen = UInt32(MemoryLayout<pid_t>.size)
            address.mSelector = kAudioProcessPropertyPID
            _ = AudioObjectGetPropertyData(obj, &address, 0, nil, &pidLen, &pid)

            var unmanagedBundle: Unmanaged<CFString>?
            var strLen = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            address.mSelector = kAudioProcessPropertyBundleID
            let status = AudioObjectGetPropertyData(obj, &address, 0, nil, &strLen, &unmanagedBundle)
            let rawBundle = (status == noErr ? (unmanagedBundle?.takeRetainedValue() as String?) : nil) ?? ""

            samples.append(MeetingAudioProcessSample(
                bundleID: rawBundle,
                executablePath: pidExecutablePath(pid),
                input: inRun != 0,
                output: outRun != 0
            ))
        }
        return Snapshot(runningBundles: running, ownBundle: own, processes: samples)
    }
}

/// Pushes immediate Core Audio HAL notifications whenever audio client processes start or stop IO,
/// ensuring meeting start/end detection reacts promptly even while DeskSide sits idle in the menu bar.
final class MeetingAudioActivityMonitor {
    private let queue = DispatchQueue(label: "com.bofinder.meeting.audio-activity", qos: .utility)
    private let onActivityChanged: @Sendable () -> Void
    private var started = false
    private var systemListenerBlock: AudioObjectPropertyListenerBlock?
    private var processListenerBlocks: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var debounceWork: DispatchWorkItem?
    private var followUpWork: DispatchWorkItem?

    init(onActivityChanged: @escaping @Sendable () -> Void) {
        self.onActivityChanged = onActivityChanged
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.started else { return }
            self.started = true
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.refreshWatchedProcesses()
                self?.scheduleNotify()
            }
            self.systemListenerBlock = block
            var addr = Self.propertyAddress(kAudioHardwarePropertyProcessObjectList)
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                self.queue,
                block
            )
            self.refreshWatchedProcesses()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self, self.started else { return }
            self.started = false
            self.debounceWork?.cancel()
            self.debounceWork = nil
            self.followUpWork?.cancel()
            self.followUpWork = nil
            if let block = self.systemListenerBlock {
                var addr = Self.propertyAddress(kAudioHardwarePropertyProcessObjectList)
                AudioObjectRemovePropertyListenerBlock(
                    AudioObjectID(kAudioObjectSystemObject),
                    &addr,
                    self.queue,
                    block
                )
                self.systemListenerBlock = nil
            }
            for (obj, block) in self.processListenerBlocks {
                var inAddr = Self.propertyAddress(kAudioProcessPropertyIsRunningInput)
                var outAddr = Self.propertyAddress(kAudioProcessPropertyIsRunningOutput)
                AudioObjectRemovePropertyListenerBlock(obj, &inAddr, self.queue, block)
                AudioObjectRemovePropertyListenerBlock(obj, &outAddr, self.queue, block)
            }
            self.processListenerBlocks.removeAll()
        }
    }

    private func refreshWatchedProcesses() {
        guard started else { return }
        let systemObj = AudioObjectID(kAudioObjectSystemObject)
        var addr = Self.propertyAddress(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObj, &addr, 0, nil, &size) == noErr, size > 0 else { return }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(systemObj, &addr, 0, nil, &size, &ids) == noErr else { return }

        let currentSet = Set(ids)
        for (oldID, block) in processListenerBlocks where !currentSet.contains(oldID) {
            var inAddr = Self.propertyAddress(kAudioProcessPropertyIsRunningInput)
            var outAddr = Self.propertyAddress(kAudioProcessPropertyIsRunningOutput)
            AudioObjectRemovePropertyListenerBlock(oldID, &inAddr, queue, block)
            AudioObjectRemovePropertyListenerBlock(oldID, &outAddr, queue, block)
            processListenerBlocks.removeValue(forKey: oldID)
        }

        for obj in ids where processListenerBlocks[obj] == nil {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.scheduleNotify()
            }
            var inAddr = Self.propertyAddress(kAudioProcessPropertyIsRunningInput)
            var outAddr = Self.propertyAddress(kAudioProcessPropertyIsRunningOutput)
            let s1 = AudioObjectAddPropertyListenerBlock(obj, &inAddr, queue, block)
            let s2 = AudioObjectAddPropertyListenerBlock(obj, &outAddr, queue, block)
            if s1 == noErr || s2 == noErr {
                processListenerBlocks[obj] = block
            }
        }
    }

    private func scheduleNotify() {
        debounceWork?.cancel()
        followUpWork?.cancel()
        let callback = onActivityChanged
        let immediate = DispatchWorkItem {
            callback()
        }
        let followUp = DispatchWorkItem {
            callback()
        }
        debounceWork = immediate
        followUpWork = followUp
        queue.asyncAfter(deadline: .now() + 0.15, execute: immediate)
        queue.asyncAfter(deadline: .now() + MeetingDetector.endGraceSeconds + 0.25, execute: followUp)
    }

    private static func propertyAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }
}
