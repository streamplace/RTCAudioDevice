import Foundation
import AVFAudio

// Owns AVAudioSession configuration for the audio device, deriving it from what
// the device is actually doing rather than fixing it at app boot:
//  - playback only: .playback category, so media routes with full quality to
//    Bluetooth (A2DP), AirPlay, etc., and no record-side routing rules apply.
//  - recording (with or without playout): .playAndRecord with Bluetooth options
//    (including .allowBluetoothA2DP, without which headphones fall back to
//    call-quality HFP or refuse to route at all).
//  - idle: deactivate with .notifyOthersOnDeactivation so other apps' audio resumes.
final class AudioSessionCoordinator {
  private struct Config: Equatable {
    let category: AVAudioSession.Category
    let mode: AVAudioSession.Mode
    let options: AVAudioSession.CategoryOptions
    let active: Bool
  }

  private let audioSession: AVAudioSession
  private var applied: Config?

  init(audioSession: AVAudioSession) {
    self.audioSession = audioSession
  }

  private func desiredConfig(play: Bool, record: Bool) -> Config {
    if record {
      return Config(category: .playAndRecord,
                    mode: .default,
                    options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP],
                    active: true)
    }
    if play {
      return Config(category: .playback,
                    mode: .moviePlayback,
                    options: [],
                    active: true)
    }
    return Config(category: .playback, mode: .default, options: [], active: false)
  }

  func needsChange(play: Bool, record: Bool) -> Bool {
    desiredConfig(play: play, record: record) != applied
  }

  // Forget what we think is applied, e.g. after an interruption or media services
  // reset deactivated the session behind our back.
  func invalidate() {
    applied = nil
  }

  @discardableResult
  func apply(play: Bool, record: Bool) -> Bool {
    let desired = desiredConfig(play: play, record: record)
    guard desired != applied else {
      return true
    }

    if !desired.active {
      do {
        try audioSession.setActive(false, options: [.notifyOthersOnDeactivation])
      } catch {
        // Deactivation can fail if e.g. other I/O is still running; not critical.
        print("AudioSessionCoordinator: deactivate failed (ignoring): \(error)")
      }
      applied = desired
      return true
    }

    do {
      try audioSession.setCategory(desired.category, mode: desired.mode, options: desired.options)
      try audioSession.setActive(true)
    } catch {
      print("AudioSessionCoordinator: failed to apply category=\(desired.category.rawValue) mode=\(desired.mode.rawValue): \(error)")
      applied = nil
      return false
    }
    applied = desired
    print("AudioSessionCoordinator applied: \(audioSession.describedState)")
    return true
  }
}

protocol AudioSessionHandler: AnyObject {
  var audioSession: AVAudioSession { get }
  
  func handleInterruptionBegan(applicationWasSuspended: Bool)
  
  func handleInterruptionEnd(shouldResume: Bool)
  
  func handleAudioRouteChange()
  
  func handleMediaServerWereReset()
  
  func handleMediaServerWereLost()
}

extension AudioSessionHandler {
  func subscribeAudioSessionNotifications() -> [Any] {
    let center = NotificationCenter.default
    let interruptionNotificationSubscribtion = center.addObserver(forName: AVAudioSession.interruptionNotification,
                                                                  object: audioSession,
                                                                  queue: nil) { [weak self] notification in
      guard let self = self else {
        return
      }
      print(AVAudioSession.interruptionNotification)
      guard let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber,
            let interruptionType: AVAudioSession.InterruptionType = .init(rawValue: type.uintValue) else {
        print("Ignoring \(notification)")
        return
      }
      switch interruptionType {
      case .began:
        var applicationWasSuspended: Bool = false
        if #available(iOS 14.5, *) {
          if let rawReason = notification.userInfo?[AVAudioSessionInterruptionReasonKey] as? NSNumber,
             let reason: AVAudioSession.InterruptionReason = .init(rawValue: rawReason.uintValue) {
            applicationWasSuspended = reason == .appWasSuspended
          }
        } else {
          if let wasSuspended = notification.userInfo?[AVAudioSessionInterruptionWasSuspendedKey] as? NSNumber, wasSuspended.boolValue {
            applicationWasSuspended = true
          }
        }
        self.handleInterruptionBegan(applicationWasSuspended: applicationWasSuspended)
      case .ended:
        var shouldResume = false
        if let type = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber {
          let interruptionOptions: AVAudioSession.InterruptionOptions = .init(rawValue: type.uintValue)
          shouldResume = interruptionOptions.contains(.shouldResume)
        }
        self.handleInterruptionEnd(shouldResume: shouldResume)
      @unknown default:
        return
      }
      
    }
    let routeChangeNotificationSubscribtion = center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                                                 object: audioSession,
                                                                 queue: nil) { [weak self] notification in
      guard let self = self else {
        return
      }
      print("\(AVAudioSession.routeChangeNotification): \(notification) -> \(self.audioSession.describedState)")
      self.handleAudioRouteChange()
    }
    
    let mediaServicesWereLostNotificationSubscribtion = center.addObserver(forName: AVAudioSession.mediaServicesWereLostNotification,
                                                                           object: audioSession,
                                                                           queue: nil) { [weak self] notification in
      print(AVAudioSession.mediaServicesWereLostNotification)
      guard let self = self else {
        return
      }
      self.handleMediaServerWereLost()
    }
    let mediaServicesWereResetNotificationSubscribtion = center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                                                            object: audioSession,
                                                                            queue: nil) { [weak self] notification in
      print(AVAudioSession.mediaServicesWereResetNotification)
      guard let self = self else {
        return
      }
      self.handleMediaServerWereReset()
    }
    
    return [
      interruptionNotificationSubscribtion,
      routeChangeNotificationSubscribtion,
      mediaServicesWereLostNotificationSubscribtion,
      mediaServicesWereResetNotificationSubscribtion
    ]
  }
  
  func unsubscribeAudioSessionNotifications(observers: [Any]) {
    let center = NotificationCenter.default
    for observer in observers {
      center.removeObserver(observer)
    }
  }

  // Opt the built-in mic into stereo capture when it's the active input. Unlike
  // configureStereoRecording below, this never calls setPreferredInput, so it can't
  // steal routing from an external input the user chose (e.g. a Bluetooth mic).
  func configureStereoCapture() {
    guard let builtInMic = audioSession.currentRoute.inputs.first(where: { $0.portType == .builtInMic }) else {
      return
    }
    guard let dataSources = builtInMic.dataSources,
          let frontStereo = dataSources.first(where: { $0.orientation == .front }),
          frontStereo.supportedPolarPatterns?.contains(.stereo) == true else {
      return
    }
    do {
      try frontStereo.setPreferredPolarPattern(.stereo)
      try builtInMic.setPreferredDataSource(frontStereo)
      try audioSession.setPreferredInputOrientation(.portrait)
    } catch {
      print("Unable to configure stereo capture: \(error)")
    }
  }

  func configureStereoRecording() {
    // Find the built-in microphone input.
    guard let availableInputs = audioSession.availableInputs,
          let builtInMicInput = availableInputs.first(where: { $0.portType == .builtInMic }) else {
      print("The device must have a built-in microphone.")
      return
    }
    
    // Make the built-in microphone input the preferred input.
    do {
      try audioSession.setPreferredInput(builtInMicInput)
    } catch {
      print("Unable to set the built-in mic as the preferred input.")
      return
    }
    
    
    guard let preferredInput = audioSession.preferredInput,
          let dataSources = preferredInput.dataSources,
          let frontStereo = dataSources.first(where: { $0.orientation == .front }),
          let supportedPolarPatterns = frontStereo.supportedPolarPatterns else {
      print("No polar patterns.")
      return
    }
    var isStereoSupported = false
    do {
      isStereoSupported = supportedPolarPatterns.contains(.stereo)
      // If the data source supports stereo, set it as the preferred polar pattern.
      if isStereoSupported {
        // Set the preferred polar pattern to stereo.
        try frontStereo.setPreferredPolarPattern(.stereo)
      }
      
      // Set the preferred data source and polar pattern.
      try preferredInput.setPreferredDataSource(frontStereo)
      
      // Update the input orientation to match the current user interface orientation.
      try audioSession.setPreferredInputOrientation(.portrait)
      
    } catch {
      print("Unable to select the \(frontStereo.dataSourceName) data source: \(error)")
    }
  }
}

