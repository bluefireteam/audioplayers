import AVKit
import Combine

private let defaultPlaybackRate: Double = 1.0

private let defaultVolume: Double = 1.0

private let defaultReleaseMode: ReleaseMode = ReleaseMode.release

typealias Completer = () -> Void

typealias CompleterError = (Error?) -> Void

enum ReleaseMode: String {
  case stop
  case release
  case loop
}

/// A one-shot claim shared by the two arms of the player item status
/// observation set up in `setUpPlayerItemStatusObservation` below.
///
/// KVO callouts for `AVPlayerItem.status` arrive on whichever thread produced
/// the transition (a field crash report had one on a background thread and the
/// next on the main queue), so a plain `Bool` would not actually exclude the
/// second resume this exists to exclude.
///
/// `@unchecked Sendable` because the only mutable state is `claimed`, and every
/// read and write of it happens under `lock`.
private final class OneShotResumeLatch: @unchecked Sendable {
  private let lock = NSLock()
  private var claimed = false

  /// `true` for the first caller only; every later caller gets `false`.
  func claim() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if claimed {
      return false
    }
    claimed = true
    return true
  }
}

@MainActor class WrappedMediaPlayer {
  private(set) var eventHandler: AudioPlayersStreamHandler
  private(set) var isPlaying: Bool
  var releaseMode: ReleaseMode

  private var reference: AudioplayersDarwinPlugin
  private var player: AVPlayer
  private var playbackRate: Double
  private var volume: Double
  private var url: String?

  private var completionObserver: TimeObserver?
  private var playerItemStatusObservation: NSKeyValueObservation?
  init(
    reference: AudioplayersDarwinPlugin,
    eventHandler: AudioPlayersStreamHandler,
    player: AVPlayer = AVPlayer.init(),
    playbackRate: Double = defaultPlaybackRate,
    volume: Double = defaultVolume,
    releaseMode: ReleaseMode = defaultReleaseMode,
    url: String? = nil
  ) {
    self.reference = reference
    self.eventHandler = eventHandler
    self.player = player
    self.completionObserver = nil
    self.playerItemStatusObservation = nil

    self.isPlaying = false
    self.playbackRate = playbackRate
    self.volume = volume
    self.releaseMode = releaseMode
    self.url = url
    setUpPlayerObservation(player)
  }

  func setSourceUrl(
    url: String,
    isLocal: Bool,
    mimeType: String? = nil
  ) async throws {
    let playbackStatus = player.currentItem?.status

    if self.url != url || playbackStatus == .failed || playbackStatus == nil {
      reset()
      self.url = url
      let playerItem = try createPlayerItem(url: url, isLocal: isLocal, mimeType: mimeType)
      // Need to observe item status immediately after creating:
      try await setUpPlayerItemStatusObservation(playerItem)
      // Needs to be called after the preparation has completed.
      self.updateDuration()

      self.setUpSoundCompletedObserver(self.player, playerItem)
      self.eventHandler.onPrepared(isPrepared: true)
    } else {
      if playbackStatus == .readyToPlay {
        self.eventHandler.onPrepared(isPrepared: true)
      }
    }
  }

  func getDuration() -> Int? {
    guard let duration = getDurationCMTime() else {
      return nil
    }
    return fromCMTime(time: duration)
  }

  func getCurrentPosition() -> Int? {
    guard let time = getCurrentCMTime() else {
      return nil
    }
    return fromCMTime(time: time)
  }

  func pause() {
    isPlaying = false
    player.pause()
  }

  func resume() {
    isPlaying = true
    configParameters(player: player)
    if #available(iOS 10.0, macOS 10.12, *) {
      player.playImmediately(atRate: Float(playbackRate))
    } else {
      player.play()
    }
    updateDuration()
  }

  func setVolume(volume: Double) {
    self.volume = volume
    player.volume = Float(volume)
  }

  func setPlaybackRate(playbackRate: Double) {
    self.playbackRate = playbackRate
    if isPlaying {
      // Setting the rate causes the player to resume playing. So setting it only, when already playing.
      player.rate = Float(playbackRate)
    }
  }

  func seek(time: CMTime) async {
    guard player.currentItem != nil else {
      return
    }
    await player.seek(to: time)
    if !self.isPlaying {
      self.player.pause()
    }
    self.eventHandler.onSeekComplete()
  }

  func stop() async {
    pause()
    if (getCurrentPosition() ?? 0) != 0 {
      await seek(time: toCMTime(millis: 0))
    }
  }

  func release() async {
    if self.isPlaying {
      pause()
    }
    self.reset()
  }

  func dispose() async {
    await release()
    removePlayerObservation(player)
    self.eventHandler.dispose()
  }

  private func getDurationCMTime() -> CMTime? {
    return player.currentItem?.asset.duration
  }

  private func getCurrentCMTime() -> CMTime? {
    return player.currentItem?.currentTime()
  }

  private func createPlayerItem(
    url: String,
    isLocal: Bool,
    mimeType: String? = nil
  ) throws -> AVPlayerItem {
    guard
      let parsedUrl = isLocal
        ? URL(fileURLWithPath: url.deletingPrefix("file://")) : URL(string: url)
    else {
      throw AudioPlayerError.error("Url not valid: \(url)")
    }

    let playerItem: AVPlayerItem

    if let unwrappedMimeType = mimeType {
      if #available(iOS 17, macOS 14.0, *) {
        let asset = AVURLAsset(
          url: parsedUrl, options: [AVURLAssetOverrideMIMETypeKey: unwrappedMimeType])
        playerItem = AVPlayerItem(asset: asset)
      } else {
        let asset = AVURLAsset(
          url: parsedUrl, options: ["AVURLAssetOutOfBandMIMETypeKey": unwrappedMimeType])
        playerItem = AVPlayerItem(asset: asset)
      }
    } else {
      playerItem = AVPlayerItem(url: parsedUrl)
    }

    playerItem.audioTimePitchAlgorithm = AVAudioTimePitchAlgorithm.timeDomain
    return playerItem
  }

  private var cancellables = Set<AnyCancellable>()

  private func setUpPlayerObservation(_ player: AVPlayer) {
    player.publisher(for: \.timeControlStatus)
      .removeDuplicates()
      .receive(on: DispatchQueue.main)
      .sink { status in
        switch status {
        case .paused:
          self.eventHandler.onPlayingStateUpdate(isPlaying: false)
        case .playing:
          self.eventHandler.onPlayingStateUpdate(isPlaying: true)
        @unknown default:
          break
        }
      }
      .store(in: &cancellables)
  }

  private func removePlayerObservation(_ player: AVPlayer) {
    cancellables.removeAll()
  }

  // The `.readyToPlay` arm used to resume the continuation WITHOUT tearing the
  // observation down: the teardown only ran after the `await` returned, one
  // MainActor hop later. A media services reset landing inside that hop fails
  // every AVPlayer in the process, forces the item to `.failed`, re-enters the
  // still live observation and resumes the SAME continuation a second time,
  // which the Swift runtime makes fatal by design.
  //
  // Two changes, both inside this function:
  //   1. the `.readyToPlay` arm invalidates BEFORE it resumes, which is what
  //      the `.failed` arm already did via `reset()`. This is the sufficient
  //      fix.
  //   2. a one-shot latch guards BOTH arms. Belt and braces rather than a
  //      proven need: a double callout within a single flush is not excluded by
  //      the evidence, and the latch closes that case for two lines per arm.
  //
  // Related: #1982, which reports continuation misuse in this function.
  private func setUpPlayerItemStatusObservation(
    _ playerItem: AVPlayerItem
  ) async throws {
    let resumeLatch = OneShotResumeLatch()
    try await withCheckedThrowingContinuation { continuation in
      playerItemStatusObservation = playerItem.observe(\AVPlayerItem.status) {
        [weak self] (playerItem, change) in
        guard let self = self else {
          return
        }
        let status = playerItem.status
        self.eventHandler.onLog(message: "player status: \(status), change: \(change)")

        switch status {
        case .readyToPlay:
          guard resumeLatch.claim() else {
            return
          }
          // Tear the observation down BEFORE resuming, so that a status change
          // arriving before the awaiting body runs cannot re-enter it.
          self.playerItemStatusObservation?.invalidate()
          self.playerItemStatusObservation = nil
          continuation.resume()
        case .failed:
          guard resumeLatch.claim() else {
            return
          }
          self.reset()
          continuation.resume(throwing: AudioPlayerError.error("Failed to set playerItem"))
        default:
          // Do not resume continuation yet
          break
        }
      }
      // Replacing the player item triggers continuation of the observation.
      self.player.replaceCurrentItem(with: playerItem)
    }

    playerItemStatusObservation?.invalidate()
    playerItemStatusObservation = nil
  }

  private func setUpSoundCompletedObserver(_ player: AVPlayer, _ playerItem: AVPlayerItem) {
    let observer = NotificationCenter.default.addObserver(
      forName: NSNotification.Name.AVPlayerItemDidPlayToEndTime,
      object: playerItem,
      queue: nil
    ) {
      (notification) in
      Task { @MainActor [weak self] in
        guard let self = self else {
          return
        }
        await self.onSoundComplete()
      }
    }
    self.completionObserver = TimeObserver(player: player, observer: observer)
  }

  private func configParameters(player: AVPlayer) {
    if isPlaying {
      player.volume = Float(volume)
      player.rate = Float(playbackRate)
    }
  }

  private func reset() {
    playerItemStatusObservation?.invalidate()
    playerItemStatusObservation = nil
    if let cObserver = completionObserver {
      NotificationCenter.default.removeObserver(cObserver.observer)
      completionObserver = nil
    }
    player.replaceCurrentItem(with: nil)
    self.url = nil
  }

  private func updateDuration() {
    guard let duration = player.currentItem?.asset.duration else {
      return
    }
    if CMTimeGetSeconds(duration) > 0 {
      let millis = fromCMTime(time: duration)
      eventHandler.onDuration(millis: millis)
    }
  }

  private func onSoundComplete() async {
    if !isPlaying {
      return
    }

    reference.controlAudioSession()
    eventHandler.onComplete()

    if self.releaseMode == ReleaseMode.loop {
      await seek(time: toCMTime(millis: 0))
      // The player may have been paused or stopped while seeking.
      if isPlaying {
        self.resume()
      }
    }
  }
}
