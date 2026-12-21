import 'package:audioplayers/audioplayers.dart';
import 'package:audioplayers_example/tabs/sources.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'lib/lib_source_test_data.dart';
import 'lib/lib_test_utils.dart';
import 'platform_features.dart';

void main() async {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.defaultTestTimeout = const Timeout(Duration(minutes: 5));

  await PlatformFeatures.ensureInitialized();
  final features = PlatformFeatures.instance();
  final isAndroid = !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  final audioTestDataList = await getAudioTestDataList();

  testWidgets('test asset source with special char',
      (WidgetTester tester) async {
    final player = AudioPlayer();

    await player.play(specialCharAssetTestData.source);
    await expectLater(player.onPlayerComplete.first, completes);
    await player.dispose();
  });

  testWidgets(
    'test device file source with special char',
    (WidgetTester tester) async {
      final player = AudioPlayer();

      final path = await player.audioCache.loadPath(specialCharAsset);
      expect(path, isNot(contains('%'))); // Ensure path is not URL encoded
      await player.play(DeviceFileSource(path));
      await expectLater(player.onPlayerComplete.first, completes);
      await player.dispose();
    },
    skip: kIsWeb,
  );

  testWidgets('test url source with special char', (WidgetTester tester) async {
    final player = AudioPlayer();

    await player.play(specialCharUrlTestData.source);
    await expectLater(player.onPlayerComplete.first, completes);
    await player.dispose();
  });

  testWidgets(
    'test url source with no extension',
    (WidgetTester tester) async {
      final player = AudioPlayer();

      await player.play(noExtensionAssetTestData.source);
      await expectLater(player.onPlayerComplete.first, completes);
      await player.dispose();
    },
  );

  testWidgets('data URI source', (WidgetTester tester) async {
    final player = AudioPlayer();

    await player.play(mp3DataUriTestData.source);
    await expectLater(player.onPlayerComplete.first, completes);
    await player.dispose();
  });

  testWidgets(
    'bytes array source',
    (WidgetTester tester) async {
      final player = AudioPlayer();

      await player.play((await mp3BytesTestData()).source);
      // Sources take some time to get initialized
      await tester.pumpPlatform(const Duration(seconds: 8));
      await player.stop();
      await player.dispose();
    },
    skip: !features.hasBytesSource,
  );

  group('ReleaseMode', () {
    for (final td in audioTestDataList) {
      if (features.hasReleaseModeRelease && !td.isLiveStream) {
        testWidgets('#release ${td.source}', (tester) async {
          final player = AudioPlayer();
          await player.setReleaseMode(ReleaseMode.release);

          await player.play(td.source);

          if (td.duration! < const Duration(seconds: 2)) {
            await tester.pumpPlatform(const Duration(seconds: 3));
            // No need to call stop, as it should be released by now
          } else {
            await tester.pumpPlatform(const Duration(seconds: 1));
            await player.stop();
          }
          // TODO(Gustl22): test if source was released
          expect(await player.getDuration(), null);
          expect(await player.getCurrentPosition(), null);
        });
      }
    }
  });

  group('AP events', () {
    late AudioPlayer player;

    setUp(() async {
      player = AudioPlayer(
        playerId: 'somePlayerId',
      );
    });

    void testPositionUpdater(
      LibSourceTestData td, {
      bool useTimerPositionUpdater = false,
    }) {
      final positionUpdaterName = useTimerPositionUpdater
          ? 'TimerPositionUpdater'
          : 'FramePositionUpdater';
      testWidgets(
        '#positionEvent with $positionUpdaterName: ${td.source}',
        (tester) async {
          if (useTimerPositionUpdater) {
            player.positionUpdater = TimerPositionUpdater(
              getPosition: player.getCurrentPosition,
              interval: const Duration(milliseconds: 100),
            );
          }
          final positionsStream = player.onPositionChanged;

          expectLater(positionsStream, neverEmits(null));
          Future futureExpectations;
          if (td.isLiveStream) {
            // TODO(gustl22): Live streams may have zero or null as initial
            //  position. This should be consistent across all platforms.
            futureExpectations = expectLater(
              positionsStream,
              emitsThrough(greaterThan(Duration.zero)),
            );
          } else {
            futureExpectations = expectLater(
              positionsStream,
              emitsInOrder([
                Duration.zero,
                emitsThrough(greaterThan(Duration.zero)),
                emitsThrough(Duration.zero),
              ]),
            );
          }

          await player.setReleaseMode(ReleaseMode.stop);
          await player.setSource(td.source);
          await player.resume();
          await tester.pumpGlobalFrames(const Duration(seconds: 5));

          expect(
            player.state,
            anyOf([PlayerState.completed, PlayerState.playing]),
          );
          await player.stop();
          expect(player.state, PlayerState.stopped);

          await futureExpectations;

          await player.dispose();
        },
        timeout: const Timeout(Duration(seconds: 30)),
        skip:
            // FIXME(gustl22): [FLAKY] macos 13 fails on live streams.
            (isMacOS && td.isLiveStream) ||
                // FIXME(gustl22): Android provides no position for samples
                //  shorter than 0.5 seconds.
                (isAndroid &&
                    !td.isLiveStream &&
                    td.duration! < const Duration(seconds: 1)),
      );
    }

    /// Test at least one source with [TimerPositionUpdater].
    testPositionUpdater(mp3Url1TestData, useTimerPositionUpdater: true);

    for (final td in audioTestDataList) {
      testPositionUpdater(td);
    }
  });

  group('play multiple sources', () {
    testWidgets(
      'simultaneously',
      (WidgetTester tester) async {
        final players =
            List.generate(audioTestDataList.length, (_) => AudioPlayer());

        // Start all players simultaneously
        final iterator = List<int>.generate(audioTestDataList.length, (i) => i);
        await Future.wait(
          iterator.map(
            (i) async => players[i].play(audioTestDataList[i].source),
          ),
        );
        final playerStates = players.map((player) => player.state);
        expect(
          playerStates,
          everyElement(
            (playerState) =>
                playerState != PlayerState.stopped &&
                playerState != PlayerState.paused,
          ),
        );
        await Future.wait<void>(iterator.map((i) => players[i].stop()));
        await Future.wait(players.map((p) => p.dispose()));
      },
      // FIXME: Causes media error on Android (see #1333, #1353)
      // Unexpected platform error: MediaPlayer error with
      // what:MEDIA_ERROR_UNKNOWN {what:1} extra:MEDIA_ERROR_SYSTEM
      // FIXME: Cannot play multiple players simultaneously at exactly the same
      //  time on Android Exo Player
      skip: isAndroid,
    );

    testWidgets(
      'consecutively',
      (WidgetTester tester) async {
        final player = AudioPlayer();

        for (final td in audioTestDataList) {
          await player.play(td.source);
          expect(
            player.state,
            (playerState) =>
                playerState != PlayerState.stopped &&
                playerState != PlayerState.paused,
          );
          await player.stop();
        }
        await player.dispose();
      },
    );
  });

  group('Audio Context', () {
    /// Android and iOS only: Play the same sound twice with a different audio
    /// context each. This test can be executed on a device, with either
    /// "Silent", "Vibrate" or "Ring" mode. In "Silent" or "Vibrate" mode
    /// the second sound should not be audible.
    testWidgets(
      'test changing AudioContextConfigs',
      (WidgetTester tester) async {
        final player = AudioPlayer();
        await player.setReleaseMode(ReleaseMode.stop);

        final td = wavUrl1TestData;

        var audioContext = AudioContextConfig(
          //ignore: avoid_redundant_argument_values
          route: AudioContextConfigRoute.system,
          //ignore: avoid_redundant_argument_values
          respectSilence: false,
        ).build();
        await AudioPlayer.global.setAudioContext(audioContext);
        await player.setAudioContext(audioContext);

        await player.play(td.source);
        await expectLater(player.onPlayerComplete.first, completes);

        audioContext = AudioContextConfig(
          //ignore: avoid_redundant_argument_values
          route: AudioContextConfigRoute.system,
          respectSilence: true,
        ).build();
        await AudioPlayer.global.setAudioContext(audioContext);
        await player.setAudioContext(audioContext);

        await player.resume();
        await expectLater(player.onPlayerComplete.first, completes);
        await player.dispose();
      },

      // FIXME: Causes media error on Android API 24 (min)
      // PlatformException(AndroidAudioError, MEDIA_ERROR_UNKNOWN {what:1},
      // MEDIA_ERROR_UNKNOWN {extra:-19}, null)
      // FIXME: [FLAKY] Audio Source sometimes does not play the second time on
      //  Android Exo, despite resume event is triggered.
      skip: !features.hasRespectSilence || isAndroid,
    );

    testWidgets(
      'Set global AudioContextConfig on unsupported platforms',
      (WidgetTester tester) async {
        final audioContext = AudioContextConfig().build();
        final globalLogFuture = AudioPlayer.global.onLog.first;
        await AudioPlayer.global.setAudioContext(audioContext);

        expect(
          await globalLogFuture,
          contains('Setting AudioContext is not supported'),
        );

        final player = AudioPlayer();
        final logFuture = player.onLog.first;
        await player.setAudioContext(audioContext);
        expect(
          await logFuture,
          contains('Setting AudioContext is not supported'),
        );

        await player.dispose();
      },
      skip: features.hasRespectSilence,
    );

    /// Android and iOS only: Play the same sound twice with a different audio
    /// context each. This test can be executed on a device, with either
    /// "Silent", "Vibrate" or "Ring" mode. In "Silent" or "Vibrate" mode
    /// the second sound should not be audible.
    testWidgets(
      'test changing AudioContextConfigs in LOW_LATENCY mode',
      (WidgetTester tester) async {
        final player = AudioPlayer();
        await player.setReleaseMode(ReleaseMode.stop);
        // ignore: deprecated_member_use
        player.setPlayerMode(PlayerMode.lowLatency);

        final td = wavUrl1TestData;

        var audioContext = AudioContextConfig(
          //ignore: avoid_redundant_argument_values
          route: AudioContextConfigRoute.system,
          //ignore: avoid_redundant_argument_values
          respectSilence: false,
        ).build();
        await AudioPlayer.global.setAudioContext(audioContext);
        await player.setAudioContext(audioContext);

        await player.play(td.source);
        // Low latency mode does not emit a complete event
        await tester.pumpPlatform(
          (td.duration ?? Duration.zero) + const Duration(seconds: 8),
        );
        expect(player.state, PlayerState.playing);
        await player.stop();
        expect(player.state, PlayerState.stopped);

        audioContext = AudioContextConfig(
          //ignore: avoid_redundant_argument_values
          route: AudioContextConfigRoute.system,
          respectSilence: true,
        ).build();
        await AudioPlayer.global.setAudioContext(audioContext);
        await player.setAudioContext(audioContext);

        await player.resume();
        // Low latency mode does not emit a complete event
        await tester.pumpPlatform(
          (td.duration ?? Duration.zero) + const Duration(seconds: 8),
        );
        expect(player.state, PlayerState.playing);
        await player.stop();
        expect(player.state, PlayerState.stopped);

        await player.dispose();
      },
      skip: !features.hasRespectSilence || !features.hasLowLatency,
    );

    /// The replaced audio focus request must not be able to pause the player.
    testWidgets(
      'Keep playing after changing the audio focus while playing (#2062)',
      (WidgetTester tester) async {
        final player = AudioPlayer();
        await player.setReleaseMode(ReleaseMode.loop);
        await player.setAudioContext(
          AudioContext(
            android: const AudioContextAndroid(
              // ignore: avoid_redundant_argument_values
              audioFocus: AndroidAudioFocus.gain,
            ),
          ),
        );
        await player.play(AssetSource(mp3Asset));
        await tester.pumpPlatform(const Duration(seconds: 2));

        await player.setAudioContext(
          AudioContext(
            android: const AudioContextAndroid(
              audioFocus: AndroidAudioFocus.gainTransient,
            ),
          ),
        );
        // Give the system time to notify the listeners about focus changes.
        await tester.pumpPlatform(const Duration(seconds: 3));

        final position = await player.getCurrentPosition();
        await tester.pumpPlatform(const Duration(seconds: 2));
        expect(await player.getCurrentPosition(), greaterThan(position!));

        await player.dispose();
      },
      skip: !isAndroid,
    );
  });

  testWidgets('Race condition on play and pause (#1687)',
      (WidgetTester tester) async {
    final player = AudioPlayer();

    final futurePlay = player.play(mp3Url1TestData.source);

    // Player is still in `stopped` state as it isn't playing yet.
    expect(player.state, PlayerState.stopped);
    expect(player.desiredState, PlayerState.playing);

    // Execute `pause` before `play` has finished.
    final futurePause = player.pause();
    expect(player.desiredState, PlayerState.paused);

    await futurePlay;
    await futurePause;

    expect(player.state, PlayerState.paused);

    await player.dispose();
  });

  testWidgets(
    'Pause on playbackRate 0 and resume only with playbackRate > 0',
    (WidgetTester tester) async {
      final player = AudioPlayer();
      await player.play(mp3Url1TestData.source);
      expect(player.state, PlayerState.playing);

      // A rate of 0 pauses the player.
      await player.setPlaybackRate(0);
      expect(player.state, PlayerState.paused);

      // Resuming has no effect while the rate is 0.
      await player.resume();
      await tester.pump(const Duration(seconds: 1));
      expect(player.state, PlayerState.paused);

      // Setting a rate while paused does not resume (#468).
      await player.setPlaybackRate(1);
      await tester.pump(const Duration(seconds: 1));
      expect(player.state, PlayerState.paused);

      await player.resume();
      expect(player.state, PlayerState.playing);

      await player.dispose();
    },
    skip: !features.hasPlaybackRate,
  );

  group('Call twice:', () {
    testWidgets('SetSource', (WidgetTester tester) async {
      final player = AudioPlayer();
      await player.setSource(mp3Url1TestData.source);
      expect(player.state, PlayerState.stopped);
      await player.setSource(mp3Url1TestData.source);
      expect(player.state, PlayerState.stopped);
      await player.dispose();
      expect(player.state, PlayerState.disposed);
    });
    testWidgets('Play', (WidgetTester tester) async {
      final player = AudioPlayer();
      await player.play(mp3Url1TestData.source);
      expect(player.state, PlayerState.playing);
      await player.play(mp3Url1TestData.source);
      expect(player.state, PlayerState.playing);
      await player.dispose();
      expect(player.state, PlayerState.disposed);
    });
    testWidgets('Pause', (WidgetTester tester) async {
      final player = AudioPlayer();
      await player.play(mp3Url1TestData.source);
      expect(player.state, PlayerState.playing);
      await player.pause();
      expect(player.state, PlayerState.paused);
      await player.pause();
      expect(player.state, PlayerState.paused);
      await player.dispose();
      expect(player.state, PlayerState.disposed);
    });
    testWidgets('Resume', (WidgetTester tester) async {
      final player = AudioPlayer();
      await player.setSource(mp3Url1TestData.source);
      expect(player.state, PlayerState.stopped);
      await player.resume();
      expect(player.state, PlayerState.playing);
      await player.resume();
      expect(player.state, PlayerState.playing);
      await player.dispose();
      expect(player.state, PlayerState.disposed);
    });
    testWidgets('Stop', (WidgetTester tester) async {
      final player = AudioPlayer();
      await player.play(mp3Url1TestData.source);
      expect(player.state, PlayerState.playing);
      await player.stop();
      expect(player.state, PlayerState.stopped);
      await player.stop();
      expect(player.state, PlayerState.stopped);
      await player.dispose();
      expect(player.state, PlayerState.disposed);
    });
    testWidgets('Release', (WidgetTester tester) async {
      final player = AudioPlayer();
      await player.play(mp3Url1TestData.source);
      expect(player.state, PlayerState.playing);
      await player.release();
      expect(player.state, PlayerState.stopped);
      await player.release();
      expect(player.state, PlayerState.stopped);
      await player.dispose();
      expect(player.state, PlayerState.disposed);
    });
  });

  group(
    'Android only:',
    () {
      /// The test is auditory only!
      /// It will succeed even if the wrong source is played.
      testWidgets('Released wrong source on LOW_LATENCY (#1672)',
          (WidgetTester tester) async {
        var player = AudioPlayer()
          // ignore: deprecated_member_use
          ..setPlayerMode(PlayerMode.lowLatency)
          ..setReleaseMode(ReleaseMode.stop);

        await player.play(wavAsset1TestData.source);
        await tester.pumpPlatform(const Duration(seconds: 1));
        await player.stop();

        await player.play(wavAsset2TestData.source);
        await tester.pumpPlatform(const Duration(seconds: 1));
        await player.stop();

        player = AudioPlayer()
          // ignore: deprecated_member_use
          ..setPlayerMode(PlayerMode.lowLatency)
          ..setReleaseMode(ReleaseMode.stop);

        // This should play the new source, not the old one:
        await player.play(wavAsset1TestData.source);
        await tester.pumpPlatform(const Duration(seconds: 1));
        await player.stop();

        await player.play(wavAsset2TestData.source);
        await tester.pumpPlatform(const Duration(seconds: 1));
        await player.stop();
      });
    },
    skip: !features.hasLowLatency,
  );
}
