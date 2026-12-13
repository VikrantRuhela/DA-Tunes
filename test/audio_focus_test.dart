import 'dart:async';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:da_tunes/core/services/duck_volume_controller.dart';
import 'package:da_tunes/core/services/impl/dual_player_engine.dart';
import 'package:da_tunes/core/services/platform_audio_backend.dart';
import 'package:da_tunes/core/services/playback_controller.dart';
import 'package:da_tunes/core/services/source_manager.dart';
import 'package:da_tunes/core/services/stream_resolver.dart';
import 'package:da_tunes/core/services/system_media_session_manager.dart';
import 'package:da_tunes/domain/entities/audio_stream.dart';
import 'package:da_tunes/shared/models/music_models.dart';
import 'package:da_tunes/shared/models/playback_state.dart';

class RecordingAudioBackend implements PlatformAudioBackend {
  final _eventController = StreamController<PlatformAudioEvent>.broadcast();
  final List<double> volumeHistory = [];
  double _volume = 1.0;
  String _state = 'idle';

  @override
  Future<void> initialize() async {
    _state = 'ready';
  }

  @override
  Future<void> dispose() async {
    await _eventController.close();
  }

  @override
  Future<void> load(String url) async {
    _state = 'ready';
  }

  @override
  Future<void> play() async {
    _state = 'playing';
    _eventController.add(const PlatformPlaybackStarted());
  }

  @override
  Future<void> pause() async {
    _state = 'paused';
    _eventController.add(const PlatformPlaybackPaused());
  }

  @override
  Future<void> resume() async {
    _state = 'playing';
    _eventController.add(const PlatformPlaybackStarted());
  }

  @override
  Future<void> stop() async {
    _state = 'idle';
    _eventController.add(const PlatformPlaybackStopped());
  }

  @override
  Future<void> seek(Duration position) async {}

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume;
    volumeHistory.add(volume);
  }

  @override
  Future<void> mute() async {
    volumeHistory.add(0.0);
  }

  @override
  Future<void> unmute() async {
    volumeHistory.add(_volume);
  }

  @override
  Future<void> setSpeed(double speed) async {}

  @override
  Future<void> setLoopMode(bool enabled) async {}

  @override
  Future<void> setShuffle(bool enabled) async {}

  @override
  Duration get currentPosition => Duration.zero;

  @override
  Duration get duration => const Duration(minutes: 3);

  @override
  Duration get bufferedPosition => Duration.zero;

  double get volume => _volume;

  @override
  double get speed => 1.0;

  @override
  String get currentState => _state;

  @override
  Stream<PlatformAudioEvent> get eventStream => _eventController.stream;
}

class FakeStreamResolver extends StreamResolver {
  FakeStreamResolver() : super(SourceManager());

  @override
  Future<AudioStream> resolve({
    required String trackId,
    required String providerId,
    String? songTitle,
    String? artist,
    Duration? duration,
    StreamQuality quality = StreamQuality.auto,
  }) async {
    return AudioStream(
      id: trackId,
      providerId: providerId,
      streamUrl: 'https://example.com/$trackId.mp4',
      mimeType: 'audio/mp4',
      bitrate: 128000,
      duration: const Duration(minutes: 3),
      expiresAt: DateTime.now().add(const Duration(hours: 4)),
      headers: const {},
      quality: 'highest',
      codec: 'mp4',
      isLive: false,
      isCached: false,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (methodCall) async => '.');
  });

  group('DuckVolumeController', () {
    test('fades smoothly down and back up while preserving master volume', () async {
      final duckCtrl = DuckVolumeController();
      duckCtrl.setMasterVolume(0.8);
      final steps = <double>[];

      await duckCtrl.animateTo(
        0.25,
        duration: const Duration(milliseconds: 120),
        onStep: (v) async => steps.add(v),
      );

      expect(steps.length, greaterThanOrEqualTo(3));
      expect(steps.first, lessThan(0.8));
      expect(steps.last, closeTo(0.20, 0.001));
      expect(duckCtrl.masterVolume, 0.8);
      expect(duckCtrl.duckMultiplier, closeTo(0.25, 0.001));

      // Changing user master volume mid-duck scales by current duck multiplier.
      duckCtrl.setMasterVolume(0.6);
      expect(duckCtrl.effectiveVolume, closeTo(0.15, 0.001));

      final restoreSteps = <double>[];
      await duckCtrl.animateTo(
        1.0,
        duration: const Duration(milliseconds: 120),
        onStep: (v) async => restoreSteps.add(v),
      );
      expect(restoreSteps.length, greaterThanOrEqualTo(3));
      expect(restoreSteps.last, closeTo(0.6, 0.001));
      expect(duckCtrl.duckMultiplier, 1.0);
      duckCtrl.dispose();
    });

    test('rapid overlapping fades cancel prior fade without jumping or sticking low', () async {
      final duckCtrl = DuckVolumeController();
      duckCtrl.setMasterVolume(1.0);
      final steps = <double>[];

      unawaited(
        duckCtrl.animateTo(
          0.25,
          duration: const Duration(milliseconds: 250),
          onStep: (v) async => steps.add(v),
        ),
      );

      await Future.delayed(const Duration(milliseconds: 75));
      await duckCtrl.animateTo(
        1.0,
        duration: const Duration(milliseconds: 100),
        onStep: (v) async => steps.add(v),
      );

      expect(duckCtrl.duckMultiplier, 1.0);
      expect(duckCtrl.effectiveVolume, 1.0);
      expect(steps.last, 1.0);
      duckCtrl.dispose();
    });
  });

  group('Android Audio Focus state machine', () {
    late RecordingAudioBackend backendA;
    late RecordingAudioBackend backendB;
    late DualPlayerEngine engine;
    late PlaybackController controller;
    int focusRequests = 0;
    int focusAbandons = 0;

    final songList = [
      const Song(
        id: 'track_1',
        title: 'Track 1',
        artist: 'Artist 1',
        album: 'Album',
        duration: Duration(minutes: 3),
        artworkUrl: null,
        source: 'youtube_music',
        lyrics: null,
      ),
      const Song(
        id: 'track_2',
        title: 'Track 2',
        artist: 'Artist 2',
        album: 'Album',
        duration: Duration(minutes: 3),
        artworkUrl: null,
        source: 'youtube_music',
        lyrics: null,
      ),
    ];

    setUp(() async {
      focusRequests = 0;
      focusAbandons = 0;
      backendA = RecordingAudioBackend();
      backendB = RecordingAudioBackend();
      engine = DualPlayerEngine(backendA, backendB, FakeStreamResolver());
      controller = PlaybackController(engine);
      SystemMediaSessionManager.controller = controller;
      controller.setAudioFocusCallbacks(
        onRequestAudioFocus: () async {
          focusRequests++;
          return true;
        },
        onAbandonAudioFocus: () async {
          focusAbandons++;
        },
      );
      await controller.setQueue(songList, queueMode: QueueMode.playlist);
      await controller.setVolume(80);
      expect(focusRequests, 1);
    });

    tearDown(() async {
      await controller.stop();
      controller.dispose();
      await engine.dispose();
    });

    test('AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK smoothly ducks and AUDIOFOCUS_GAIN restores user volume', () async {
      backendA.volumeHistory.clear();

      await SystemMediaSessionManager.handleAndroidAudioFocusForTesting(
        AndroidAudioFocus.lossTransientCanDuck,
      );
      await Future.delayed(const Duration(milliseconds: 350));

      expect(controller.status, PlaybackStatus.playing);
      expect(controller.settings.volume, 80);
      expect(backendA.volumeHistory.length, greaterThanOrEqualTo(4));
      expect(backendA.volume, closeTo(0.20, 0.01));

      // Seek during duck must preserve ducked audible level.
      await controller.seek(const Duration(seconds: 15));
      expect(backendA.volume, closeTo(0.20, 0.01));

      backendA.volumeHistory.clear();
      await SystemMediaSessionManager.handleAndroidAudioFocusForTesting(
        AndroidAudioFocus.gain,
      );
      await Future.delayed(const Duration(milliseconds: 550));

      expect(backendA.volumeHistory.length, greaterThanOrEqualTo(5));
      expect(backendA.volume, closeTo(0.80, 0.01));
      expect(controller.settings.volume, 80);
    });

    test('AUDIOFOCUS_LOSS_TRANSIENT pauses when playing and resumes on AUDIOFOCUS_GAIN', () async {
      await SystemMediaSessionManager.handleAndroidAudioFocusForTesting(
        AndroidAudioFocus.lossTransient,
      );

      expect(controller.status, PlaybackStatus.paused);
      expect(controller.pausedByAudioFocus, isTrue);

      await SystemMediaSessionManager.handleAndroidAudioFocusForTesting(
        AndroidAudioFocus.gain,
      );

      expect(controller.status, PlaybackStatus.playing);
      expect(controller.pausedByAudioFocus, isFalse);
      expect(backendA.volume, closeTo(0.80, 0.01));
    });

    test('AUDIOFOCUS_LOSS permanently pauses and does not resume on AUDIOFOCUS_GAIN', () async {
      await SystemMediaSessionManager.handleAndroidAudioFocusForTesting(
        AndroidAudioFocus.loss,
      );

      expect(controller.status, PlaybackStatus.paused);
      expect(controller.pausedByAudioFocus, isFalse);

      await SystemMediaSessionManager.handleAndroidAudioFocusForTesting(
        AndroidAudioFocus.gain,
        hasPendingFocusRequest: false,
      );

      expect(controller.status, PlaybackStatus.paused);
      expect(controller.pausedByAudioFocus, isFalse);
    });

    test('Manual pause during transient interruption prevents auto-resume on AUDIOFOCUS_GAIN', () async {
      await SystemMediaSessionManager.handleAndroidAudioFocusForTesting(
        AndroidAudioFocus.lossTransient,
      );
      expect(controller.status, PlaybackStatus.paused);
      expect(controller.pausedByAudioFocus, isTrue);

      await controller.pause();
      expect(controller.pausedByAudioFocus, isFalse);
      expect(focusAbandons, greaterThanOrEqualTo(1));

      await SystemMediaSessionManager.handleAndroidAudioFocusForTesting(
        AndroidAudioFocus.gain,
        hasPendingFocusRequest: false,
      );

      expect(controller.status, PlaybackStatus.paused);
    });

    test('Already manually paused playback does not resume on transient focus cycle', () async {
      await controller.pause();
      expect(controller.status, PlaybackStatus.paused);
      expect(controller.pausedByAudioFocus, isFalse);

      await SystemMediaSessionManager.handleAndroidAudioFocusForTesting(
        AndroidAudioFocus.lossTransient,
      );
      expect(controller.pausedByAudioFocus, isFalse);

      await SystemMediaSessionManager.handleAndroidAudioFocusForTesting(
        AndroidAudioFocus.gain,
      );
      expect(controller.status, PlaybackStatus.paused);
    });

    test('Rapid focus sequence (DUCK -> GAIN -> LOSS_TRANSIENT -> GAIN) recovers cleanly at full volume', () async {
      await SystemMediaSessionManager.handleAndroidAudioFocusForTesting(
        AndroidAudioFocus.lossTransientCanDuck,
      );
      await Future.delayed(const Duration(milliseconds: 60));
      await SystemMediaSessionManager.handleAndroidAudioFocusForTesting(
        AndroidAudioFocus.gain,
      );
      await Future.delayed(const Duration(milliseconds: 60));
      await SystemMediaSessionManager.handleAndroidAudioFocusForTesting(
        AndroidAudioFocus.lossTransient,
      );
      expect(controller.status, PlaybackStatus.paused);
      expect(controller.pausedByAudioFocus, isTrue);

      await SystemMediaSessionManager.handleAndroidAudioFocusForTesting(
        AndroidAudioFocus.gain,
      );
      expect(controller.status, PlaybackStatus.playing);
      expect(backendA.volume, closeTo(0.80, 0.01));
    });
  });
}
