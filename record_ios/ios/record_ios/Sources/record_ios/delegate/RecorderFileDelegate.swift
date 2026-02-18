import AVFoundation
import CoreMedia
import Foundation

class RecorderFileDelegate: NSObject, AudioRecordingFileDelegate {
  var config: RecordConfig?

  // Audio capture
  private var audioEngine: AVAudioEngine?
  private var converter: AVAudioConverter?
  private let bus = 0

  // File writing (compressed formats)
  private var assetWriter: AVAssetWriter?
  private var assetWriterInput: AVAssetWriterInput?

  // File writing (PCM/WAV)
  private var pcmFileHandle: FileHandle?
  private var pcmBytesWritten: UInt32 = 0

  // Timestamp management
  private var sampleCount: Int64 = 0
  private var outputSampleRate: Double = 0

  // Amplitude
  private var amplitude: Float = -160.0

  // State
  private var path: String?
  private var m_isPaused: Bool = false
  private var onRecord: () -> ()
  private var onPause: () -> ()
  private var onStop: () -> ()
  private let manageAudioSession: Bool

  // Format description cache for CMSampleBuffer creation
  private var formatDescription: CMAudioFormatDescription?

  init(manageAudioSession: Bool, onRecord: @escaping () -> (), onPause: @escaping () -> (), onStop: @escaping () -> ()) {
    self.manageAudioSession = manageAudioSession
    self.onRecord = onRecord
    self.onPause = onPause
    self.onStop = onStop
  }

  func start(config: RecordConfig, path: String) throws {
    try deleteFile(path: path)
    try initAVAudioSession(config: config, manageAudioSession: manageAudioSession)

    let audioEngine = AVAudioEngine()
    try setVoiceProcessing(echoCancel: config.echoCancel, autoGain: config.autoGain, audioEngine: audioEngine)

    let srcFormat = audioEngine.inputNode.inputFormat(forBus: 0)

    let effectiveChannels = min(config.numChannels, Int(srcFormat.channelCount))
    let effectiveSampleRate = min(config.sampleRate, 48000)

    guard let dstFormat = AVAudioFormat(
      commonFormat: .pcmFormatFloat32,
      sampleRate: Double(effectiveSampleRate),
      channels: AVAudioChannelCount(effectiveChannels),
      interleaved: true
    ) else {
      throw RecorderError.error(
        message: "Failed to start recording",
        details: "Format is not supported: \(effectiveSampleRate)Hz - \(effectiveChannels) channels."
      )
    }

    guard let converter = AVAudioConverter(from: srcFormat, to: dstFormat) else {
      throw RecorderError.error(
        message: "Failed to start recording",
        details: "Format conversion is not possible."
      )
    }
    converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue

    let isLinearPCM = (config.encoder == AudioEncoder.pcm16bits.rawValue || config.encoder == AudioEncoder.wav.rawValue)

    if isLinearPCM {
      try setupPCMFile(path: path, sampleRate: effectiveSampleRate, channels: effectiveChannels)
    } else {
      try setupAssetWriter(path: path, config: config)
    }

    // Create and cache format description for CMSampleBuffer creation
    self.formatDescription = try createFormatDescription(format: dstFormat)

    audioEngine.inputNode.installTap(
      onBus: bus,
      bufferSize: 1024,
      format: srcFormat
    ) { [weak self] buffer, _ in
      self?.processAudioBuffer(buffer: buffer, dstFormat: dstFormat, converter: converter)
    }

    audioEngine.prepare()
    try audioEngine.start()

    self.audioEngine = audioEngine
    self.converter = converter
    self.outputSampleRate = Double(effectiveSampleRate)
    self.sampleCount = 0
    self.m_isPaused = false
    self.path = path
    self.config = config

    onRecord()
  }

  func stop(completionHandler: @escaping (String?) -> ()) {
    m_isPaused = true

    stopEngine()

    if let writer = assetWriter, writer.status == .writing {
      assetWriterInput?.markAsFinished()
      writer.finishWriting { [weak self] in
        guard let self = self else { return }
        let resultPath = self.path
        self.cleanup()
        completionHandler(resultPath)
        self.onStop()
      }
    } else if pcmFileHandle != nil {
      finalizePCMFile()
      let resultPath = path
      cleanup()
      completionHandler(resultPath)
      onStop()
    } else {
      let resultPath = path
      cleanup()
      completionHandler(resultPath)
      onStop()
    }
  }

  func pause() {
    guard !m_isPaused else { return }
    m_isPaused = true
    onPause()
  }

  func resume() {
    guard m_isPaused else { return }
    m_isPaused = false
    onRecord()
  }

  func cancel() throws {
    guard let path = path else { return }

    m_isPaused = true
    stopEngine()

    if let writer = assetWriter {
      assetWriterInput?.markAsFinished()
      writer.cancelWriting()
    }

    pcmFileHandle?.closeFile()

    cleanup()
    try deleteFile(path: path)
  }

  func getAmplitude() -> Float {
    return amplitude
  }

  func dispose() {
    stop { _ in }
  }

  // MARK: - AVAssetWriter Setup

  private func setupAssetWriter(path: String, config: RecordConfig) throws {
    let url = URL(fileURLWithPath: path)
    let fileType = getAssetWriterFileType(config: config)
    let outputSettings = try getAssetWriterOutputSettings(config: config)

    let writer = try AVAssetWriter(url: url, fileType: fileType)

    // Fragmented MP4: each fragment is self-contained and playable independently.
    // If the app is killed, audio up to the last completed fragment is preserved.
    writer.movieFragmentInterval = CMTime(seconds: 1.0, preferredTimescale: 1000)

    let input = AVAssetWriterInput(mediaType: .audio, outputSettings: outputSettings)
    input.expectsMediaDataInRealTime = true

    guard writer.canAdd(input) else {
      throw RecorderError.error(
        message: "Failed to start recording",
        details: "Cannot add audio input to asset writer."
      )
    }
    writer.add(input)

    guard writer.startWriting() else {
      throw RecorderError.error(
        message: "Failed to start recording",
        details: writer.error?.localizedDescription ?? "Unknown asset writer error."
      )
    }
    writer.startSession(atSourceTime: .zero)

    self.assetWriter = writer
    self.assetWriterInput = input
  }

  // MARK: - PCM/WAV Setup

  private func setupPCMFile(path: String, sampleRate: Int, channels: Int) throws {
    let fileManager = FileManager.default
    fileManager.createFile(atPath: path, contents: nil)

    guard let fileHandle = FileHandle(forWritingAtPath: path) else {
      throw RecorderError.error(message: "Failed to start recording", details: "Cannot create file at path: \(path)")
    }

    // Write placeholder WAV header (44 bytes), updated on stop
    let header = createWavHeader(sampleRate: sampleRate, channels: channels, bitsPerSample: 16, dataSize: 0)
    fileHandle.write(header)

    self.pcmFileHandle = fileHandle
    self.pcmBytesWritten = 0
  }

  // MARK: - Audio Processing

  private func processAudioBuffer(buffer: AVAudioPCMBuffer, dstFormat: AVAudioFormat, converter: AVAudioConverter) {
    guard !m_isPaused else { return }

    guard let convertedBuffer = convertBuffer(buffer: buffer, dstFormat: dstFormat, converter: converter) else {
      return
    }

    updateAmplitude(buffer: convertedBuffer)

    if assetWriter != nil {
      writeToAssetWriter(buffer: convertedBuffer)
    } else if pcmFileHandle != nil {
      writeToPCMFile(buffer: convertedBuffer)
    }
  }

  private func writeToAssetWriter(buffer: AVAudioPCMBuffer) {
    guard let input = assetWriterInput, input.isReadyForMoreMediaData else { return }
    guard let writer = assetWriter, writer.status == .writing else { return }

    let frameCount = Int(buffer.frameLength)
    guard frameCount > 0 else { return }

    let presentationTime = CMTime(value: sampleCount, timescale: CMTimeScale(outputSampleRate))

    guard let sampleBuffer = createCMSampleBuffer(from: buffer, presentationTime: presentationTime) else {
      return
    }

    if input.append(sampleBuffer) {
      sampleCount += Int64(frameCount)
    }
  }

  private func writeToPCMFile(buffer: AVAudioPCMBuffer) {
    guard let fileHandle = pcmFileHandle else { return }
    guard let floatData = buffer.floatChannelData else { return }

    let frameCount = Int(buffer.frameLength)
    let channels = Int(buffer.format.channelCount)

    // Convert Float32 interleaved to Int16 little-endian
    var int16Data = Data(capacity: frameCount * channels * 2)
    for i in 0..<(frameCount * channels) {
      let sample = floatData[0][i]
      let clamped = max(-1.0, min(1.0, sample))
      let int16Value = Int16(clamped * Float(Int16.max))
      var le = int16Value.littleEndian
      int16Data.append(Data(bytes: &le, count: 2))
    }

    fileHandle.write(int16Data)
    sampleCount += Int64(frameCount)
    pcmBytesWritten += UInt32(int16Data.count)
  }

  // MARK: - CMSampleBuffer Creation

  private func createFormatDescription(format: AVAudioFormat) throws -> CMAudioFormatDescription {
    let channels = Int(format.channelCount)

    var asbd = AudioStreamBasicDescription(
      mSampleRate: format.sampleRate,
      mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
      mBytesPerPacket: UInt32(channels * 4),
      mFramesPerPacket: 1,
      mBytesPerFrame: UInt32(channels * 4),
      mChannelsPerFrame: UInt32(channels),
      mBitsPerChannel: 32,
      mReserved: 0
    )

    var desc: CMAudioFormatDescription?
    let status = CMAudioFormatDescriptionCreate(
      allocator: kCFAllocatorDefault,
      asbd: &asbd,
      layoutSize: 0,
      layout: nil,
      magicCookieSize: 0,
      magicCookie: nil,
      extensions: nil,
      formatDescriptionOut: &desc
    )

    guard status == noErr, let formatDesc = desc else {
      throw RecorderError.error(message: "Failed to start recording", details: "Cannot create audio format description.")
    }

    return formatDesc
  }

  private func createCMSampleBuffer(from pcmBuffer: AVAudioPCMBuffer, presentationTime: CMTime) -> CMSampleBuffer? {
    guard let fmtDesc = formatDescription else { return nil }
    guard let floatData = pcmBuffer.floatChannelData else { return nil }

    let frameCount = Int(pcmBuffer.frameLength)
    let channels = Int(pcmBuffer.format.channelCount)
    let dataSize = frameCount * channels * MemoryLayout<Float>.size

    // Create CMBlockBuffer and copy PCM data into it
    var blockBuffer: CMBlockBuffer?
    var status = CMBlockBufferCreateWithMemoryBlock(
      allocator: kCFAllocatorDefault,
      memoryBlock: nil,
      blockLength: dataSize,
      blockAllocator: kCFAllocatorDefault,
      customBlockSource: nil,
      offsetToData: 0,
      dataLength: dataSize,
      flags: 0,
      blockBufferOut: &blockBuffer
    )
    guard status == kCMBlockBufferNoErr, let block = blockBuffer else { return nil }

    status = CMBlockBufferReplaceDataBytes(
      with: UnsafeRawPointer(floatData[0]),
      blockBuffer: block,
      offsetIntoDestination: 0,
      dataLength: dataSize
    )
    guard status == kCMBlockBufferNoErr else { return nil }

    // Create CMSampleBuffer
    var sampleBuffer: CMSampleBuffer?
    let sampleStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
      allocator: kCFAllocatorDefault,
      dataBuffer: block,
      formatDescription: fmtDesc,
      sampleCount: frameCount,
      presentationTimeStamp: presentationTime,
      packetDescriptions: nil,
      sampleBufferOut: &sampleBuffer
    )
    guard sampleStatus == noErr else { return nil }

    return sampleBuffer
  }

  // MARK: - Buffer Conversion

  private func convertBuffer(buffer: AVAudioPCMBuffer, dstFormat: AVAudioFormat, converter: AVAudioConverter) -> AVAudioPCMBuffer? {
    let inputCallback: AVAudioConverterInputBlock = { inNumPackets, outStatus in
      outStatus.pointee = .haveData
      return buffer
    }

    let capacity = (UInt32(dstFormat.sampleRate) * dstFormat.channelCount * buffer.frameLength)
      / (UInt32(buffer.format.sampleRate) * buffer.format.channelCount)

    guard let convertedBuffer = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: capacity) else {
      return nil
    }

    var error: NSError?
    converter.convert(to: convertedBuffer, error: &error, withInputFrom: inputCallback)
    if error != nil {
      print("Unable to convert input buffer: \(error!)")
      return nil
    }

    return convertedBuffer
  }

  // MARK: - Amplitude

  private func updateAmplitude(buffer: AVAudioPCMBuffer) {
    guard let floatData = buffer.floatChannelData else { return }

    let frameCount = Int(buffer.frameLength)
    let channels = Int(buffer.format.channelCount)
    var maxSample: Float = 0.0

    for i in 0..<(frameCount * channels) {
      let absSample = abs(floatData[0][i])
      if absSample > maxSample {
        maxSample = absSample
      }
    }

    if maxSample > 0 {
      amplitude = 20 * log10(maxSample)
    } else {
      amplitude = -160.0
    }
  }

  // MARK: - WAV Header

  private func createWavHeader(sampleRate: Int, channels: Int, bitsPerSample: Int, dataSize: UInt32) -> Data {
    var header = Data(capacity: 44)
    let byteRate = UInt32(sampleRate * channels * bitsPerSample / 8)
    let blockAlign = UInt16(channels * bitsPerSample / 8)
    let chunkSize = UInt32(36) + dataSize

    func appendUInt32LE(_ value: UInt32) {
      var le = value.littleEndian
      header.append(Data(bytes: &le, count: 4))
    }
    func appendUInt16LE(_ value: UInt16) {
      var le = value.littleEndian
      header.append(Data(bytes: &le, count: 2))
    }

    header.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
    appendUInt32LE(chunkSize)
    header.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
    header.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
    appendUInt32LE(16) // subchunk1 size
    appendUInt16LE(1)  // PCM format
    appendUInt16LE(UInt16(channels))
    appendUInt32LE(UInt32(sampleRate))
    appendUInt32LE(byteRate)
    appendUInt16LE(blockAlign)
    appendUInt16LE(UInt16(bitsPerSample))
    header.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
    appendUInt32LE(dataSize)

    return header
  }

  private func finalizePCMFile() {
    guard let fileHandle = pcmFileHandle, let path = path else { return }
    fileHandle.closeFile()

    // Update WAV header with actual data size
    guard let updateHandle = FileHandle(forWritingAtPath: path) else { return }

    let chunkSize = UInt32(36) + pcmBytesWritten

    // Update RIFF chunk size at offset 4
    updateHandle.seek(toFileOffset: 4)
    var chunkSizeLE = chunkSize.littleEndian
    updateHandle.write(Data(bytes: &chunkSizeLE, count: 4))

    // Update data subchunk size at offset 40
    updateHandle.seek(toFileOffset: 40)
    var dataSizeLE = pcmBytesWritten.littleEndian
    updateHandle.write(Data(bytes: &dataSizeLE, count: 4))

    updateHandle.closeFile()
  }

  // MARK: - Helpers

  private func stopEngine() {
    if let engine = audioEngine {
      engine.inputNode.removeTap(onBus: bus)
      engine.stop()
      do {
        try setVoiceProcessing(echoCancel: false, autoGain: false, audioEngine: engine)
      } catch {}
    }
    audioEngine = nil
    converter = nil
  }

  private func cleanup() {
    assetWriter = nil
    assetWriterInput = nil
    pcmFileHandle = nil
    formatDescription = nil
    path = nil
    config = nil
    amplitude = -160.0
    sampleCount = 0
    pcmBytesWritten = 0
  }

  private func deleteFile(path: String) throws {
    do {
      let fileManager = FileManager.default
      if fileManager.fileExists(atPath: path) {
        try fileManager.removeItem(atPath: path)
      }
    } catch {
      throw RecorderError.error(message: "Failed to delete previous recording", details: error.localizedDescription)
    }
  }
}
