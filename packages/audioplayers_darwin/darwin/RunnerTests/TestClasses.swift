import AVFoundation
import Testing

@testable import audioplayers_darwin

#if os(iOS)
  import Flutter
#else
  import FlutterMacOS
#endif

/// An AVPlayer subclass that holds seeks while `holdsSeeks` is set, until `finishSeeks` forwards
/// them to the player.
final class InspectableAVPlayer: AVPlayer {
  /// Whether following seeks are held.
  var holdsSeeks = false
  private(set) var heldSeeks: [(time: CMTime, completionHandler: @Sendable (Bool) -> Void)] = []

  override func seek(to time: CMTime, completionHandler: @escaping @Sendable (Bool) -> Void) {
    guard holdsSeeks else {
      super.seek(to: time, completionHandler: completionHandler)
      return
    }
    heldSeeks.append((time: time, completionHandler: completionHandler))
  }

  /// Forwards the held seeks to the player.
  func finishSeeks() {
    let seeks = heldSeeks
    heldSeeks.removeAll()
    for seek in seeks {
      super.seek(to: seek.time, completionHandler: seek.completionHandler)
    }
  }
}

final class StubAVFactory: WrappedAVObjectFactory {
  let avPlayer: AVPlayer

  init(player: AVPlayer = InspectableAVPlayer()) {
    self.avPlayer = player
  }

  func player() -> AVPlayer {
    return avPlayer
  }
}

final class StubBinaryMessenger: NSObject, FlutterBinaryMessenger {
  func send(onChannel channel: String, message: Data?) {}
  func send(
    onChannel channel: String,
    message: Data?,
    binaryReply callback: FlutterBinaryReply? = nil
  ) {}
  func setMessageHandlerOnChannel(
    _ channel: String,
    binaryMessageHandler handler: FlutterBinaryMessageHandler? = nil
  ) -> FlutterBinaryMessengerConnection {
    return 0
  }
  func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {}
}

/// How long the tests wait for a method call or an event, before they fail.
let waitTimeout: Duration = .seconds(30)

/// Waits until `body` calls its completion handler, and returns the passed value, or `nil` if
/// `timeout` passed before.
///
/// The timeout is measured on the main actor, so it does not expire while the main thread is
/// blocked.
@MainActor func waitForCompletion<T>(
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
@MainActor final class TestEventSink {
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

/// Creates a silent WAV file, so the tests do not depend on assets or the network.
func createSilentWavFile(seconds: Int = 10) throws -> URL {
  let sampleRate: UInt32 = 8000
  let dataSize = sampleRate * UInt32(seconds)
  var data = Data()
  func append<T: FixedWidthInteger>(_ value: T) {
    withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
  }
  data.append(contentsOf: Array("RIFF".utf8))
  append(UInt32(36) + dataSize)
  data.append(contentsOf: Array("WAVEfmt ".utf8))
  append(UInt32(16))  // Size of the format chunk
  append(UInt16(1))  // PCM
  append(UInt16(1))  // Mono
  append(sampleRate)
  append(sampleRate)  // Byte rate
  append(UInt16(1))  // Block align
  append(UInt16(8))  // Bits per sample
  data.append(contentsOf: Array("data".utf8))
  append(dataSize)
  data.append(Data(repeating: 128, count: Int(dataSize)))

  let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
  try data.write(to: url)
  return url
}
