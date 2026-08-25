import Foundation
import WebRTC
import AVFoundation

final class AUAudioUnitRTCAudioDevice: NSObject {
  let audioSession = AVAudioSession.sharedInstance()
  private let queue = DispatchQueue(label: "AUAudioUnitRTCAudioDevice")

  private lazy var sessionCoordinator = AudioSessionCoordinator(audioSession: audioSession)

  private var audioUnit: AUAudioUnit?
  private var subscribtions: [Any]?
  private var shouldPlay = false
  private var shouldRecord = false

  // Set when mediaserverd dies: the existing AUAudioUnit is a zombie and must be recreated.
  private var audioUnitNeedsRecreation = false
  private var restartAttempts = 0
  private var restartScheduled = false
  private static let maxRestartAttempts = 5
  private static let restartDelay = DispatchTimeInterval.milliseconds(500)

  private var isInterrupted_ = false
  private var isInterrupted: Bool {
    get {
      queue.sync {
        isInterrupted_
      }
    }
    set {
      queue.sync {
        isInterrupted_ = newValue
      }
    }
  }

  var delegate_: RTCAudioDeviceDelegate?
  private var delegate: RTCAudioDeviceDelegate? {
    get {
      queue.sync {
        delegate_
      }
    }
    set {
      queue.sync {
        delegate_ = newValue
      }
    }
  }

  private lazy var audioInputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                                    sampleRate: audioSession.sampleRate,
                                                    channels: AVAudioChannelCount(min(2, audioSession.inputNumberOfChannels)),
                                                    interleaved: true) {
    didSet {
      guard oldValue != audioInputFormat else { return }
      delegate?.notifyAudioInputParametersChange()
    }
  }

  private lazy var audioOutputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                                     sampleRate: audioSession.sampleRate,
                                                     channels: AVAudioChannelCount(min(2, audioSession.outputNumberOfChannels)),
                                                     interleaved: true) {
    didSet {
      guard oldValue != audioOutputFormat else { return }
      delegate?.notifyAudioOutputParametersChange()
    }
  }

  private (set) lazy var inputLatency = audioSession.inputLatency {
    didSet {
      guard oldValue != inputLatency else { return }
      delegate?.notifyAudioInputParametersChange()
    }
  }

  private (set) lazy var outputLatency = audioSession.outputLatency {
    didSet {
      guard oldValue != outputLatency else { return }
      delegate?.notifyAudioOutputParametersChange()
    }
  }

  override init() {
    super.init()
  }

  private func stopAudioUnit(_ label: String) {
    guard let audioUnit = audioUnit, audioUnit.isRunning else { return }
    measureTime(label: "AVAudioUnit stop hardware to \(label)") {
      audioUnit.stopHardware()
      guard let delegate = self.delegate else {
        return
      }
      delegate.notifyAudioInputInterrupted()
      delegate.notifyAudioOutputInterrupted()
    }
  }

  private func stopAndUninitializeAudioUnit(_ label: String) {
    stopAudioUnit(label)
    guard let audioUnit = audioUnit, audioUnit.renderResourcesAllocated else { return }
    measureTime(label: "AVAudioUnit deallocate render resources to \(label)") {
      audioUnit.deallocateRenderResources()
    }
  }

  private func ensureAudioUnit() -> AUAudioUnit? {
    if let audioUnit = audioUnit {
      return audioUnit
    }
    // RemoteIO follows the active route (A2DP included) and passes audio through
    // unprocessed. VoiceProcessingIO would add echo cancellation while recording,
    // but forces mono voice-processed output; revisit if creator-side echo becomes
    // a problem.
    let description = AudioComponentDescription(
      componentType: kAudioUnitType_Output,
      componentSubType: kAudioUnitSubType_RemoteIO,
      componentManufacturer: kAudioUnitManufacturer_Apple,
      componentFlags: 0,
      componentFlagsMask: 0)

    let audioUnit: AUAudioUnit
    do {
      audioUnit = try AUAudioUnit.init(componentDescription: description)
    } catch let e {
      print("Failed init audio unit: \(e)")
      return nil
    }
    audioUnit.isInputEnabled = false
    audioUnit.isOutputEnabled = false
    audioUnit.maximumFramesToRender = 1024
    self.audioUnit = audioUnit
    return audioUnit
  }

  // Failures inside updateAudioUnit used to be swallowed, leaving WebRTC convinced
  // playout was running while the hardware was stopped ("reopen the app to fix").
  // Instead, retry a bounded number of times; route/state changes reset the budget.
  private func scheduleRestart(_ reason: String) {
    print("AUAudioUnitRTCAudioDevice restart needed: \(reason)")
    guard !restartScheduled else { return }
    guard restartAttempts < Self.maxRestartAttempts else {
      print("Giving up after \(restartAttempts) restart attempts; will retry on the next route or state change")
      return
    }
    restartAttempts += 1
    restartScheduled = true
    DispatchQueue.global().asyncAfter(deadline: .now() + Self.restartDelay) { [weak self] in
      guard let self = self else { return }
      guard let delegate = self.delegate else {
        self.restartScheduled = false
        return
      }
      delegate.dispatchAsync {
        self.restartScheduled = false
        measureTime(label: "Audio unit restart attempt \(self.restartAttempts)") {
          self.updateAudioUnit()
        }
      }
    }
  }

  private func updateAudioUnit() {
    if audioUnitNeedsRecreation {
      // After a media services reset the old unit is dead; drop it and start over.
      audioUnit = nil
      audioUnitNeedsRecreation = false
    }

    guard let delegate = delegate, shouldPlay || shouldRecord, !isInterrupted else {
      stopAndUninitializeAudioUnit("turn off audio unit")
      sessionCoordinator.apply(play: false, record: false)
      return
    }

    // Reconfigure the shared AVAudioSession when our needs change (e.g. playback-only
    // -> recording). Category changes glitch a running unit, so stop it first.
    if sessionCoordinator.needsChange(play: shouldPlay, record: shouldRecord) {
      stopAndUninitializeAudioUnit("reconfigure audio session")
      guard sessionCoordinator.apply(play: shouldPlay, record: shouldRecord) else {
        scheduleRestart("audio session configuration failed")
        return
      }
      if shouldRecord {
        configureStereoCapture()
      }
    }

    guard let audioUnit = ensureAudioUnit() else {
      scheduleRestart("audio unit creation failed")
      return
    }

    audioUnit.dumpState(label: "Before audio unit update")

    if audioUnit.isInputEnabled != shouldRecord {
      stopAndUninitializeAudioUnit("toggle input")
      measureTime(label: "AVAudioUnit toggle input") {
        audioUnit.isInputEnabled = shouldRecord
      }
    }

    if audioUnit.isOutputEnabled != shouldPlay {
      stopAndUninitializeAudioUnit("toggle output")
      measureTime(label: "AVAudioUnit toggle output") {
        audioUnit.isOutputEnabled = shouldPlay
      }
    }

    let hardwareSampleRate = audioSession.sampleRate
    if shouldRecord {
      guard let rtcRecordFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: hardwareSampleRate,
        channels: AVAudioChannelCount(max(1, min(2, audioSession.inputNumberOfChannels))),
        interleaved: true) else {
        scheduleRestart("invalid record format (sampleRate=\(hardwareSampleRate), channels=\(audioSession.inputNumberOfChannels))")
        return
      }

      let bus = 1
      let outputBus = audioUnit.outputBusses[bus]
      if outputBus.format != rtcRecordFormat {
        stopAndUninitializeAudioUnit("Stop to update recording format of audioUnit.outputBusses[\(bus)]")
        var formatError: Error?
        measureTime(label: "Update recording format of audioUnit.outputBusses[\(bus)]") {
          do {
            try outputBus.setFormat(rtcRecordFormat)
            print("Record format set to: \(rtcRecordFormat)")
          } catch let e {
            formatError = e
          }
        }
        if let formatError = formatError {
          scheduleRestart("Failed update audioUnit.outputBusses[\(bus)].format of audio unit: \(formatError)")
          return
        }
      }
      audioInputFormat = rtcRecordFormat

      measureTime(label: "AVAudioUnit define inputHandler") {
        let deliverRecordedData = delegate.deliverRecordedData
        let renderBlock = audioUnit.renderBlock
        let customRenderBlock: RTCAudioDeviceRenderRecordedDataBlock = { actionFlags, timestamp, inputBusNumber, frameCount, abl, renderContext in
          return renderBlock(actionFlags, timestamp, frameCount, inputBusNumber, abl, nil)
        }
        audioUnit.inputHandler = { actionFlags, timestamp, frameCount, inputBusNumber in
          let status = deliverRecordedData(actionFlags, timestamp, inputBusNumber, frameCount, nil, nil, customRenderBlock)
          if status != noErr {
            print("Failed to deliver audio data: \(status)")
          }
        }
      }
      inputLatency = audioSession.inputLatency
    }

    if shouldPlay {
      guard let rtcPlayFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: hardwareSampleRate,
        channels: AVAudioChannelCount(max(1, min(2, audioSession.outputNumberOfChannels))),
        interleaved: true) else {
        scheduleRestart("invalid play format (sampleRate=\(hardwareSampleRate), channels=\(audioSession.outputNumberOfChannels))")
        return
      }
      let bus = 0;
      let inputBus = audioUnit.inputBusses[bus]
      if inputBus.format != rtcPlayFormat {
        stopAndUninitializeAudioUnit("Stop to update playout format of audioUnit.inputBusses[\(bus)]")
        var formatError: Error?
        measureTime(label: "Update playout format of audioUnit.inputBusses[\(bus)]") {
          do {
            try inputBus.setFormat(rtcPlayFormat)
            print("Play format set to: \(rtcPlayFormat)")
          } catch let e {
            formatError = e
          }
        }
        if let formatError = formatError {
          scheduleRestart("Failed update audioUnit.inputBusses[\(bus)].format of audio unit: \(formatError)")
          return
        }
      }
      audioOutputFormat = rtcPlayFormat

      if audioUnit.outputProvider == nil {
        measureTime(label: "AVAudioUnit define outputProvider") {
          let getPlayoutData = delegate.getPlayoutData
          // NOTE: No need to stop or unitialized AU before change property
          audioUnit.outputProvider = { (actionFlags, timestamp, frameCount, inputBusNumber, inputData) -> AUAudioUnitStatus in
            return getPlayoutData(actionFlags, timestamp, inputBusNumber, frameCount, inputData)
          }
        }
      }
      outputLatency = audioSession.outputLatency
    }

    if !audioUnit.renderResourcesAllocated {
      var allocateError: Error?
      measureTime(label: "AVAudioUnit allocate render resources") {
        do {
          try audioUnit.allocateRenderResources()
        }
        catch let e {
          allocateError = e
        }
      }
      if let allocateError = allocateError {
        scheduleRestart("allocateRenderResources error: \(allocateError)")
        return
      }
    }
    if !audioUnit.isRunning {
      var startError: Error?
      measureTime(label: "AVAudioUnit start hardware") {
        do {
          try audioUnit.startHardware()
        }
        catch let e {
          startError = e
        }
      }
      if let startError = startError {
        scheduleRestart("startHardware error: \(startError)")
        return
      }
    }
    restartAttempts = 0
    audioUnit.dumpState(label: "After audio unit update")
  }
}


extension AUAudioUnitRTCAudioDevice: RTCAudioDevice {

  var deviceInputSampleRate: Double {
    guard let sampleRate = audioInputFormat?.sampleRate, sampleRate > 0 else {
      return audioSession.sampleRate
    }
    return sampleRate
  }

  var deviceOutputSampleRate: Double {
    guard let sampleRate = audioOutputFormat?.sampleRate, sampleRate > 0 else {
      return audioSession.sampleRate
    }
    return sampleRate
  }

  var inputIOBufferDuration: TimeInterval { audioSession.ioBufferDuration }

  var outputIOBufferDuration: TimeInterval { audioSession.ioBufferDuration }

  var inputNumberOfChannels: Int {
    guard let channelCount = audioInputFormat?.channelCount, channelCount > 0 else {
      return min(2, audioSession.inputNumberOfChannels)
    }
    return Int(channelCount)
  }

  var outputNumberOfChannels: Int {
    guard let channelCount = audioOutputFormat?.channelCount, channelCount > 0 else {
      return min(2, audioSession.outputNumberOfChannels)
    }
    return Int(channelCount)
  }

  var isInitialized: Bool {
    delegate != nil && audioUnit != nil
  }

  func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
    guard self.delegate == nil || self.audioUnit == nil else {
      return false
    }

    guard ensureAudioUnit() != nil else {
      return false
    }

    if subscribtions == nil {
      subscribtions = subscribeAudioSessionNotifications()
    }

    self.delegate = delegate
    return true
  }

  func terminateDevice() -> Bool {
    if let subscribtions = subscribtions {
      unsubscribeAudioSessionNotifications(observers: subscribtions)
    }
    subscribtions = nil

    shouldPlay = false
    shouldRecord = false
    updateAudioUnit()

    audioUnit = nil
    return true
  }

  var isPlayoutInitialized: Bool {
    isInitialized
  }

  func initializePlayout() -> Bool {
    return isPlayoutInitialized
  }

  var isPlaying: Bool {
    self.shouldPlay
  }

  func startPlayout() -> Bool {
    restartAttempts = 0
    shouldPlay = true
    updateAudioUnit()

    return true
  }

  func stopPlayout() -> Bool {
    restartAttempts = 0
    shouldPlay = false
    updateAudioUnit()

    return true
  }

  var isRecordingInitialized: Bool {
    isInitialized
  }

  func initializeRecording() -> Bool {
    isRecordingInitialized
  }

  var isRecording: Bool {
    shouldRecord
  }

  func startRecording() -> Bool {
    restartAttempts = 0
    shouldRecord = true
    updateAudioUnit()
    return true
  }

  func stopRecording() -> Bool {
    restartAttempts = 0
    shouldRecord = false
    updateAudioUnit()
    return true
  }
}

extension AUAudioUnitRTCAudioDevice: AudioSessionHandler {
  func handleInterruptionBegan(applicationWasSuspended: Bool) {
    guard !applicationWasSuspended else {
      // NOTE: Not an actual interruption
      return
    }
    self.isInterrupted = true
    guard let delegate = delegate else {
      return
    }
    delegate.dispatchAsync {
      // The system deactivated our session; re-apply it when the interruption ends.
      self.sessionCoordinator.invalidate()
      measureTime {
        self.updateAudioUnit()
      }
    }
  }

  func handleInterruptionEnd(shouldResume: Bool) {
    self.isInterrupted = false
    guard let delegate = delegate else {
      return
    }
    delegate.dispatchAsync {
      self.restartAttempts = 0
      measureTime {
        self.updateAudioUnit()
      }
    }
  }

  func handleAudioRouteChange() {
    guard let delegate = delegate else {
      return
    }
    delegate.dispatchAsync {
      self.restartAttempts = 0
      measureTime {
        self.updateAudioUnit()
      }
    }
  }

  func handleMediaServerWereReset() {
    guard let delegate = delegate else {
      return
    }
    delegate.dispatchAsync {
      self.audioUnitNeedsRecreation = true
      self.sessionCoordinator.invalidate()
      self.restartAttempts = 0
      measureTime {
        self.updateAudioUnit()
      }
    }
  }

  func handleMediaServerWereLost() {
    guard let delegate = delegate else {
      return
    }
    delegate.dispatchAsync {
      // The unit is unusable until media services come back; don't call into it,
      // just make sure the reset path builds a fresh one.
      self.audioUnitNeedsRecreation = true
      self.sessionCoordinator.invalidate()
    }
  }
}
