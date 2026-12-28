import AVFoundation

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

#if os(iOS)
  /// An audio session that records the categories it is set to.
  final class RecordingAudioSession: AudioCategorySession {
    private(set) var category: AVAudioSession.Category
    private(set) var categoryOptions: AVAudioSession.CategoryOptions
    private(set) var routeSharingPolicy: AVAudioSession.RouteSharingPolicy
    private(set) var setCategoryCount = 0

    init(
      category: AVAudioSession.Category, options: AVAudioSession.CategoryOptions = [],
      policy: AVAudioSession.RouteSharingPolicy = .default
    ) {
      self.category = category
      self.categoryOptions = options
      self.routeSharingPolicy = policy
    }

    func setCategory(
      _ category: AVAudioSession.Category, options: AVAudioSession.CategoryOptions
    ) throws {
      self.category = category
      self.categoryOptions = options
      self.routeSharingPolicy = .default
      setCategoryCount += 1
    }
  }
#endif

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

/// Thrown when a method call or an event did not complete within the timeout.
struct WaitTimeoutError: Error, CustomStringConvertible {
  let description: String
}

/// Waits until `body` calls its completion handler, and returns the passed value, or throws a
/// `WaitTimeoutError` naming `subject` if `timeout` passed before.
///
/// The timeout is measured on the main actor, so it does not expire while the main thread is
/// blocked.
///
/// Like `waitForResult` of the Pigeon test plugin in flutter/packages, see:
/// https://github.com/flutter/packages/blob/e900712bd2e733c0c26d49f9b92ec5ffd3db6fbc/packages/pigeon/platform_tests/test_plugin/darwin/test_plugin/Sources/test_plugin/TestPlugin.swift#L2633-L2654
@MainActor func waitForCompletion<T>(
  for subject: @autoclosure @escaping () -> String, timeout: Duration = waitTimeout,
  _ body: (@escaping (T) -> Void) -> Void
) async throws -> T {
  let resumer = Resumer<T>()
  return try await withCheckedThrowingContinuation { continuation in
    resumer.continuation = continuation
    resumer.timeoutTask = Task { @MainActor in
      guard (try? await Task.sleep(for: timeout)) != nil else {
        return
      }
      let error = WaitTimeoutError(
        description: "Timed out after \(timeout) waiting for \(subject())")
      resumer.resume(with: .failure(error))
    }
    body { value in resumer.resume(with: .success(value)) }
  }
}

/// Resumes a continuation only once, either with the result or on timeout, and cancels the timeout.
@MainActor private final class Resumer<T> {
  var continuation: CheckedContinuation<T, any Error>?
  var timeoutTask: Task<Void, Never>?

  func resume(with result: Result<T, any Error>) {
    continuation?.resume(with: result)
    continuation = nil
    timeoutTask?.cancel()
    timeoutTask = nil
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

  /// Waits until the event with the given name was received the given number of times, and throws
  /// if it was not received in time.
  func waitForEvent(_ name: String, count: Int = 1) async throws {
    if self.count(of: name) >= count {
      return
    }
    let subject = { "\(name), received \(self.count(of: name)) of \(count)" }
    _ = try await waitForCompletion(for: subject()) { (resume: @escaping (Bool) -> Void) in
      waiters.append((name: name, count: count, resume: resume))
    }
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
