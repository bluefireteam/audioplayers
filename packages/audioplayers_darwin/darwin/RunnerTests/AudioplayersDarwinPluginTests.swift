import AVFoundation
import Testing

@testable import audioplayers_darwin

#if os(iOS)
  import Flutter
#else
  import FlutterMacOS
#endif

private let playerId = "p1"

/// The player plays a silent file, and the seek to the start of the loop is held until the test
/// forwards it, so the loop restarts at the same step on every run.
///
/// Each method call and event fails the test with what it waited for, if it does not complete
/// within `waitTimeout`. If the time limit is exceeded without such a failure, the main thread was
/// blocked.
@Suite(.timeLimit(.minutes(2)))
@MainActor struct AudioplayersDarwinPluginTests {

  @Test func loopRestartsAfterSeekingToStart() async throws {
    let avPlayer = InspectableAVPlayer()
    let (plugin, events) = try await createLoopingPlayer(avPlayer: avPlayer)

    try await endPlaybackAndHoldSeekToStart(avPlayer, events: events)
    try await finishSeekToStart(avPlayer, events: events)

    #expect(events.count(of: "audio.onComplete") == 1)
    #expect(plugin.getPlayer(playerId: playerId)!.isPlaying)
    #expect(avPlayer.rate > 0)
    try await call(plugin, "dispose")
  }

  @Test func loopDoesNotRestartWhenStoppedWhileSeekingToStart() async throws {
    let avPlayer = InspectableAVPlayer()
    let (plugin, events) = try await createLoopingPlayer(avPlayer: avPlayer)

    try await endPlaybackAndHoldSeekToStart(avPlayer, events: events)
    try await call(plugin, "stop")
    try await finishSeekToStart(avPlayer, events: events)

    #expect(!plugin.getPlayer(playerId: playerId)!.isPlaying)
    #expect(avPlayer.rate == 0)
    try await call(plugin, "dispose")
  }

  @Test func loopDoesNotRestartWhenPausedWhileSeekingToStart() async throws {
    let avPlayer = InspectableAVPlayer()
    let (plugin, events) = try await createLoopingPlayer(avPlayer: avPlayer)

    try await endPlaybackAndHoldSeekToStart(avPlayer, events: events)
    try await call(plugin, "pause")
    try await finishSeekToStart(avPlayer, events: events)

    #expect(!plugin.getPlayer(playerId: playerId)!.isPlaying)
    #expect(avPlayer.rate == 0)
    try await call(plugin, "dispose")
  }

  // MARK: - Helpers

  /// Creates a plugin with a looping player, which has a source and was resumed.
  private func createLoopingPlayer(avPlayer: InspectableAVPlayer) async throws -> (
    AudioplayersDarwinPlugin, TestEventSink
  ) {
    let plugin = AudioplayersDarwinPlugin(
      avFactory: StubAVFactory(player: avPlayer),
      binaryMessenger: StubBinaryMessenger())
    try await call(plugin, "create")

    let events = TestEventSink()
    _ = plugin.getPlayer(playerId: playerId)!.eventHandler.onListen(
      withArguments: nil, eventSink: events.sink)

    try await call(plugin, "setReleaseMode", ["releaseMode": "ReleaseMode.loop"])
    let url = try createSilentWavFile()
    try await call(plugin, "setSourceUrl", ["url": url.path, "isLocal": true])
    try await call(plugin, "resume")

    try #require(avPlayer.currentItem?.status == .readyToPlay)
    #expect(plugin.getPlayer(playerId: playerId)!.isPlaying)
    #expect(avPlayer.rate > 0)
    return (plugin, events)
  }

  /// Simulates that the player reached the end of its item, and holds the seek to the start of
  /// the loop. Only this seek is held, so other seeks, e.g. of a stop, still complete.
  private func endPlaybackAndHoldSeekToStart(
    _ avPlayer: InspectableAVPlayer, events: TestEventSink
  ) async throws {
    avPlayer.holdsSeeks = true
    // At the end of its item, the player pauses itself (`actionAtItemEnd` is `.pause`).
    avPlayer.pause()
    NotificationCenter.default.post(
      name: AVPlayerItem.didPlayToEndTimeNotification, object: avPlayer.currentItem)
    // The player starts the seek in the same step as it sends the complete event.
    try await events.waitForEvent("audio.onComplete")
    avPlayer.holdsSeeks = false
    #expect(avPlayer.heldSeeks.map(\.time) == [.zero])
  }

  /// Forwards the held seek to the start of the loop, and waits until the player handled it.
  ///
  /// The seek complete event is sent after the player decided whether to restart the loop.
  /// Events of previous seeks, e.g. of a stop, were already received when their call returned.
  private func finishSeekToStart(
    _ avPlayer: InspectableAVPlayer, events: TestEventSink
  ) async throws {
    let seekCompleteCount = events.count(of: "audio.onSeekComplete")
    avPlayer.finishSeeks()
    try await events.waitForEvent("audio.onSeekComplete", count: seekCompleteCount + 1)
  }

  /// Calls a method of the plugin, like it is called from Dart, and waits for its result.
  private func call(
    _ plugin: AudioplayersDarwinPlugin, _ method: String, _ arguments: [String: Any] = [:]
  ) async throws {
    var arguments = arguments
    arguments["playerId"] = playerId
    let result = try await waitForCompletion(for: method) { (completion: @escaping FlutterResult) in
      plugin.handle(FlutterMethodCall(methodName: method, arguments: arguments), result: completion)
    }
    let error = result as? FlutterError
    #expect(error == nil, "\(method) failed: \(error?.message ?? "")")
  }
}

#if os(iOS)
  @Suite struct AudioContextTests {

    @Test func applySetsChangedCategory() throws {
      let session = RecordingAudioSession(category: .soloAmbient)

      try AudioContext(category: .playback, options: []).apply(to: session)

      #expect(session.setCategoryCount == 1)
      #expect(session.category == .playback)
    }

    @Test func applySetsChangedOptions() throws {
      let session = RecordingAudioSession(category: .playback, options: [.mixWithOthers])

      try AudioContext(category: .playback, options: [.mixWithOthers, .duckOthers])
        .apply(to: session)

      #expect(session.setCategoryCount == 1)
      #expect(session.categoryOptions == [.mixWithOthers, .duckOthers])
    }

    @Test func applySkipsUnchangedCategoryAndOptions() throws {
      let session = RecordingAudioSession(category: .playback, options: [.mixWithOthers])

      try AudioContext(category: .playback, options: [.mixWithOthers]).apply(to: session)

      #expect(session.setCategoryCount == 0)
    }

    @Test func applyResetsRouteSharingPolicy() throws {
      let session = RecordingAudioSession(category: .playback, policy: .longFormAudio)

      try AudioContext(category: .playback, options: []).apply(to: session)

      #expect(session.setCategoryCount == 1)
      #expect(session.routeSharingPolicy == .default)
    }

    @Test func applyRestoresCategoryChangedOutsideOfThePlugin() throws {
      let session = RecordingAudioSession(category: .soloAmbient)
      let context = AudioContext(category: .playback, options: [])
      try context.apply(to: session)
      try session.setCategory(.record, options: [])

      try context.apply(to: session)

      #expect(session.category == .playback)
    }
  }
#endif
