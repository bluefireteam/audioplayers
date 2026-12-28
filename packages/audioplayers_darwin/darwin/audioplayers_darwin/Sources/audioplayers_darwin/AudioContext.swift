import MediaPlayer

#if os(iOS)
  /// The part of AVAudioSession that configures the category. Used for injecting a session in tests.
  protocol AudioCategorySession {
    var category: AVAudioSession.Category { get }
    var categoryOptions: AVAudioSession.CategoryOptions { get }
    var routeSharingPolicy: AVAudioSession.RouteSharingPolicy { get }
    func setCategory(
      _ category: AVAudioSession.Category, options: AVAudioSession.CategoryOptions) throws
  }

  extension AVAudioSession: AudioCategorySession {}

  struct AudioContext {
    let category: AVAudioSession.Category
    let options: [AVAudioSession.CategoryOptions]

    init() {
      self.category = .playback
      self.options = []
    }

    init(
      category: AVAudioSession.Category,
      options: [AVAudioSession.CategoryOptions]
    ) {
      self.category = category
      self.options = options
    }

    public func activateAudioSession(
      active: Bool
    ) throws {
      let session = AVAudioSession.sharedInstance()
      try session.setActive(active)
    }

    func apply(to session: AudioCategorySession = AVAudioSession.sharedInstance()) throws {
      let combinedOptions = options.reduce(AVAudioSession.CategoryOptions()) {
        [$0, $1]
      }
      // Setting the category blocks the calling thread, even if nothing changes. It also resets the
      // route sharing policy, so it is only skipped if the policy is the default one.
      if session.category == category && session.categoryOptions == combinedOptions
        && session.routeSharingPolicy == .default
      {
        return
      }
      try session.setCategory(category, options: combinedOptions)
    }

    public static func parse(args: [String: Any]) throws -> AudioContext? {
      guard let categoryString = args["category"] as! String? else {
        throw AudioPlayerError.error("Null value received for category")
      }
      guard let category = try parseCategory(category: categoryString) else {
        return nil
      }

      guard let optionStrings = args["options"] as! [String]? else {
        throw AudioPlayerError.error("Null value received for options")
      }
      let options = try optionStrings.compactMap {
        try parseCategoryOption(option: $0)
      }
      if optionStrings.count != options.count {
        return nil
      }

      return AudioContext(
        category: category,
        options: options
      )
    }

    private static func parseCategory(category: String) throws -> AVAudioSession.Category? {
      switch category {
      case "ambient":
        return .ambient
      case "soloAmbient":
        return .soloAmbient
      case "playback":
        return .playback
      case "record":
        return .record
      case "playAndRecord":
        return .playAndRecord
      case "multiRoute":
        return .multiRoute
      default:
        throw AudioPlayerError.error("Invalid Category \(category)")
      }
    }

    private static func parseCategoryOption(option: String) throws -> AVAudioSession
      .CategoryOptions?
    {
      switch option {
      case "mixWithOthers":
        return .mixWithOthers
      case "duckOthers":
        return .duckOthers
      case "allowBluetooth":
        return .allowBluetooth
      case "defaultToSpeaker":
        return .defaultToSpeaker
      case "interruptSpokenAudioAndMixWithOthers":
        return .interruptSpokenAudioAndMixWithOthers
      case "allowBluetoothA2DP":
        if #available(iOS 10.0, *) {
          return .allowBluetoothA2DP
        } else {
          throw AudioPlayerError.warning(
            "Category Option allowBluetoothA2DP is only available on iOS 10+")
        }
      case "allowAirPlay":
        if #available(iOS 10.0, *) {
          return .allowAirPlay
        } else {
          throw AudioPlayerError.warning(
            "Category Option allowAirPlay is only available on iOS 10+")
        }
      case "overrideMutedMicrophoneInterruption":
        if #available(iOS 14.5, *) {
          return .overrideMutedMicrophoneInterruption
        } else {
          throw AudioPlayerError.warning(
            "Category Option overrideMutedMicrophoneInterruption is only available on iOS 14.5+")
        }
      default:
        throw AudioPlayerError.error("Invalid Category Option \(option)")
      }
    }
  }
#else
  // no-op impl of AudioContext for macos
  struct AudioContext {
    func activateAudioSession(active: Bool) throws {
    }

    func apply() throws {
      throw AudioPlayerError.warning("AudioContext configuration is not available on macOS")
    }

    static func parse(args: [String: Any]) throws -> AudioContext? {
      return AudioContext()
    }
  }
#endif
