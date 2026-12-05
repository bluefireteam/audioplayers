// TODO: Revert. A copy of AudioplayersDarwinPluginTests with timeouts for each wait, to compare
// the hang rate of both suites in the same CI job.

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
@MainActor struct AudioplayersDarwinPluginTimeoutTests {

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
    AudioplayersDarwinPlugin, TimeoutTestEventSink
  ) {
    let plugin = AudioplayersDarwinPlugin(
      avFactory: StubAVFactory(player: avPlayer),
      binaryMessenger: StubBinaryMessenger())
    try await call(plugin, "create")

    let events = TimeoutTestEventSink()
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
    _ avPlayer: InspectableAVPlayer, events: TimeoutTestEventSink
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
    _ avPlayer: InspectableAVPlayer, events: TimeoutTestEventSink
  ) async throws {
    let seekCompleteCount = events.count(of: "audio.onSeekComplete")
    avPlayer.finishSeeks()
    try await events.waitForEvent("audio.onSeekComplete", count: seekCompleteCount + 1)
  }

  /// Calls a method of the plugin, like it is called from Dart, and waits for its result.
  private func call(
    _ plugin: AudioplayersDarwinPlugin, _ method: String, _ arguments: [String: Any] = [:],
    sourceLocation: SourceLocation = #_sourceLocation
  ) async throws {
    var arguments = arguments
    arguments["playerId"] = playerId
    let result = await waitForCompletion { (completion: @escaping FlutterResult) in
      plugin.handle(FlutterMethodCall(methodName: method, arguments: arguments), result: completion)
    }
    let completed = try #require(
      result, "\(method) did not complete within \(waitTimeout)", sourceLocation: sourceLocation)
    let error = completed as? FlutterError
    #expect(
      error == nil, "\(method) failed: \(error?.message ?? "")", sourceLocation: sourceLocation)
  }
}

// MARK: - Timeouts

/// How long the tests wait for a method call or an event, before they fail.
private let waitTimeout: Duration = .seconds(30)

/// Waits until `body` calls its completion handler, and returns the passed value, or `nil` if
/// `timeout` passed before.
///
/// The timeout is measured on the main actor, so it does not expire while the main thread is
/// blocked.
@MainActor private func waitForCompletion<T>(
  timeout: Duration = waitTimeout, _ body: (@escaping (T) -> Void) -> Void
) async -> T? {
  let resumer = Resumer<T>()
  return await withCheckedContinuation { continuation in
    resumer.continuation = continuation
    Task { @MainActor in
      try? await Task.sleep(for: timeout)
      resumer.resume(returning: nil)
    }
    body { value in resumer.resume(returning: value) }
  }
}

/// Resumes a continuation only once, either with the result or on timeout.
@MainActor private final class Resumer<T> {
  var continuation: CheckedContinuation<T?, Never>?

  func resume(returning value: T?) {
    continuation?.resume(returning: value)
    continuation = nil
  }
}

/// Records the names of the events sent on the event channel of a player.
@MainActor private final class TimeoutTestEventSink {
  private typealias Waiter = (name: String, count: Int, resume: (Bool) -> Void)

  private var eventNames: [String] = []
  private var waiters: [Waiter] = []

  /// The plugin sends the events on the main thread.
  nonisolated var sink: FlutterEventSink {
    return { [weak self] event in
      guard let name = (event as? [String: Any])?["event"] as? String else {
        return
      }
      MainActor.assumeIsolated {
        self?.add(name)
      }
    }
  }

  func count(of name: String) -> Int {
    return eventNames.filter { $0 == name }.count
  }

  /// Waits until the event with the given name was received the given number of times, and fails
  /// the test if it was not received in time.
  func waitForEvent(
    _ name: String, count: Int = 1, sourceLocation: SourceLocation = #_sourceLocation
  ) async throws {
    if self.count(of: name) >= count {
      return
    }
    let received = await waitForCompletion { (resume: @escaping (Bool) -> Void) in
      waiters.append((name: name, count: count, resume: resume))
    }
    let receivedCount = self.count(of: name)
    try #require(
      received != nil,
      "Timed out after \(waitTimeout) waiting for \(name), received \(receivedCount) of \(count)",
      sourceLocation: sourceLocation)
  }

  private func add(_ name: String) {
    eventNames.append(name)
    let receivedCount = count(of: name)
    let readyWaiters = waiters.filter { $0.name == name && $0.count <= receivedCount }
    waiters.removeAll { $0.name == name && $0.count <= receivedCount }
    readyWaiters.forEach { $0.resume(true) }
  }
}
