import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'playback_controller.dart';
import '../../shared/models/music_models.dart';
import '../../shared/models/playback_state.dart' as clean;
import 'logger_service.dart';
import '../../shared/providers/library_providers.dart';

class SystemMediaSessionManager {
  static PlaybackController? controller;
  static MyAudioHandler? _audioHandler;
  static StreamSubscription? _controllerSubscription;
  static StreamSubscription? _becomingNoisySubscription;
  static StreamSubscription? _devicesSubscription;
  static StreamSubscription? _interruptionSubscription;
  static Set<AudioDevice>? _previousDevices;
  static Timer? _positionTimer;

  static AudioSession? _audioSession;
  static AndroidAudioManager? _androidAudioManager;
  static Future<void>? _audioSetupFuture;
  static bool _hasAudioFocus = false;
  static bool _hasPendingFocusRequest = false;
  static bool _isDucked = false;

  static const double _duckVolumeMultiplier = 0.25;
  static const Duration _duckFadeOutDuration = Duration(milliseconds: 250);
  static const Duration _duckFadeInDuration = Duration(milliseconds: 450);

  static clean.PlaybackStatus? _lastStatus;
  static String? _lastSongId;
  static bool? _lastIsPlaying;
  static bool? _lastIsBuffering;

  static Future<void> initialize(PlaybackController playbackController) async {
    controller = playbackController;
    playbackController.setAudioFocusCallbacks(
      onRequestAudioFocus: requestAudioFocusForPlayback,
      onAbandonAudioFocus: abandonAudioFocus,
    );

    if (!kIsWeb) {
      _audioSetupFuture = _setupAudioSessionAndDeviceListeners();
      await _audioSetupFuture;
    }

    if (kIsWeb) return;
    if (!Platform.isAndroid && !Platform.isWindows) return;

    try {
      DALogger.info('SystemMediaSessionManager: Initializing AudioService...');
      _audioHandler = await AudioService.init(
        builder: () => MyAudioHandler(),
        config: const AudioServiceConfig(
          androidNotificationChannelId: 'com.vikrantruhela.datunes.channel.audio',
          androidNotificationChannelName: 'Music Playback',
          androidNotificationOngoing: true,
          androidShowNotificationBadge: true,
          androidNotificationIcon: 'drawable/ic_notification',
        ),
      );
      _setupStateListener();
    } catch (e, stack) {
      DALogger.error('SystemMediaSessionManager: Initialization failed', e, stack);
    }
  }

  static Future<bool> requestAudioFocusForPlayback() async {
    if (kIsWeb) return true;
    if (!Platform.isAndroid && !Platform.isIOS) return true;

    try {
      if (_audioSetupFuture != null) {
        await _audioSetupFuture;
      }

      if (Platform.isAndroid) {
        if (_hasAudioFocus) {
          return true;
        }
        final manager = _androidAudioManager ??= AndroidAudioManager();
        if (_hasPendingFocusRequest) {
          await manager.abandonAudioFocus();
          _hasPendingFocusRequest = false;
        }

        // Request Android audio focus with willPauseWhenDucked=true so Android 8+
        // delivers AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK directly to our listener
        // instead of applying abrupt OS-level ducking without smooth fades.
        final granted = await manager.requestAudioFocus(
          const AndroidAudioFocusRequest(
            gainType: AndroidAudioFocusGainType.gain,
            audioAttributes: AndroidAudioAttributes(
              contentType: AndroidAudioContentType.music,
              usage: AndroidAudioUsage.media,
            ),
            willPauseWhenDucked: true,
            onAudioFocusChanged: _handleAndroidAudioFocusChanged,
          ),
        );
        _hasAudioFocus = granted;
        _hasPendingFocusRequest = granted;
        _isDucked = false;
        if (granted) {
          await controller?.setDuckMultiplier(1.0);
        }
        DALogger.info('SystemMediaSessionManager: Android audio focus requested -> granted=$granted');
        return granted;
      }

      final session = _audioSession ?? await AudioSession.instance;
      _audioSession = session;
      return await session.setActive(true);
    } catch (e, stack) {
      DALogger.error('SystemMediaSessionManager: requestAudioFocusForPlayback failed', e, stack);
      return true;
    }
  }

  static Future<void> abandonAudioFocus() async {
    _hasAudioFocus = false;
    _hasPendingFocusRequest = false;
    _isDucked = false;
    if (kIsWeb) return;
    try {
      if (Platform.isAndroid) {
        await _androidAudioManager?.abandonAudioFocus();
      } else if (Platform.isIOS) {
        await _audioSession?.setActive(false);
      }
      await controller?.setDuckMultiplier(1.0);
    } catch (e) {
      DALogger.warning('SystemMediaSessionManager: abandonAudioFocus warning: $e');
    }
  }

  @visibleForTesting
  static Future<void> handleAndroidAudioFocusForTesting(
    AndroidAudioFocus focus, {
    bool hasPendingFocusRequest = true,
  }) async {
    if (hasPendingFocusRequest) {
      _hasPendingFocusRequest = true;
    }
    await _processAndroidAudioFocusChanged(focus);
  }

  static void _handleAndroidAudioFocusChanged(AndroidAudioFocus focus) {
    unawaited(_processAndroidAudioFocusChanged(focus));
  }

  static Future<void> _processAndroidAudioFocusChanged(AndroidAudioFocus focus) async {
    final c = controller;
    switch (focus) {
      case AndroidAudioFocus.lossTransientCanDuck:
        DALogger.info('SystemMediaSessionManager: [AudioFocus] AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK');
        if (!_hasPendingFocusRequest) return;
        _isDucked = true;
        if (c != null) {
          unawaited(c.setDuckMultiplier(_duckVolumeMultiplier, duration: _duckFadeOutDuration));
        }
        break;

      case AndroidAudioFocus.lossTransient:
        DALogger.info('SystemMediaSessionManager: [AudioFocus] AUDIOFOCUS_LOSS_TRANSIENT');
        _hasAudioFocus = false;
        _hasPendingFocusRequest = true;
        if (c != null) {
          final wasPlaying = c.status == clean.PlaybackStatus.playing ||
              c.status == clean.PlaybackStatus.buffering;
          if (wasPlaying) {
            await c.pause(fromAudioFocus: true, canResumeOnFocusGain: true);
          }
          if (_isDucked) {
            _isDucked = false;
            await c.setDuckMultiplier(1.0);
          }
        }
        break;

      case AndroidAudioFocus.loss:
        DALogger.info('SystemMediaSessionManager: [AudioFocus] AUDIOFOCUS_LOSS (permanent)');
        _hasAudioFocus = false;
        _hasPendingFocusRequest = false;
        _isDucked = false;
        if (c != null) {
          await c.pause(fromAudioFocus: true, canResumeOnFocusGain: false);
          await c.setDuckMultiplier(1.0);
        }
        break;

      case AndroidAudioFocus.gain:
        DALogger.info('SystemMediaSessionManager: [AudioFocus] AUDIOFOCUS_GAIN (ducked=$_isDucked, pausedByFocus=${c?.pausedByAudioFocus})');
        if (!_hasPendingFocusRequest && !_isDucked && !(c?.pausedByAudioFocus ?? false)) {
          return;
        }
        _hasAudioFocus = true;
        _hasPendingFocusRequest = true;
        if (c == null) return;

        if (_isDucked) {
          _isDucked = false;
          unawaited(c.setDuckMultiplier(1.0, duration: _duckFadeInDuration));
        }
        if (c.pausedByAudioFocus) {
          await c.setDuckMultiplier(1.0);
          await c.resumeFromAudioFocus();
        }
        break;
    }
  }

  static Future<void> _setupAudioSessionAndDeviceListeners() async {
    try {
      final session = await AudioSession.instance;
      _audioSession = session;
      await session.configure(const AudioSessionConfiguration.music());

      _becomingNoisySubscription?.cancel();
      _becomingNoisySubscription = session.becomingNoisyEventStream.listen((_) {
        DALogger.info('SystemMediaSessionManager: Earphones disconnected. Pausing song.');
        final c = controller;
        if (c != null && c.status == clean.PlaybackStatus.playing) {
          c.pause();
        }
      });

      _interruptionSubscription?.cancel();
      if (Platform.isAndroid) {
        _androidAudioManager ??= AndroidAudioManager();
      } else {
        _interruptionSubscription = session.interruptionEventStream.listen((event) {
          final c = controller;
          if (c == null) return;
          if (event.begin) {
            if (event.type == AudioInterruptionType.duck) {
              _isDucked = true;
              unawaited(c.setDuckMultiplier(_duckVolumeMultiplier, duration: _duckFadeOutDuration));
            } else {
              final canResume = event.type == AudioInterruptionType.pause &&
                  (c.status == clean.PlaybackStatus.playing ||
                      c.status == clean.PlaybackStatus.buffering);
              unawaited(c.pause(fromAudioFocus: true, canResumeOnFocusGain: canResume));
            }
          } else {
            if (_isDucked) {
              _isDucked = false;
              unawaited(c.setDuckMultiplier(1.0, duration: _duckFadeInDuration));
            }
            if (event.type == AudioInterruptionType.pause && c.pausedByAudioFocus) {
              unawaited(c.resumeFromAudioFocus());
            }
          }
        });
      }

      _devicesSubscription?.cancel();
      _devicesSubscription = session.devicesStream.listen((devices) {
        final currentDevices = devices.toSet();
        if (_previousDevices != null) {
          final removed = _previousDevices!.difference(currentDevices);
          for (final device in removed) {
            final typeStr = device.type.toString().toLowerCase();
            final nameStr = device.name.toLowerCase();
            final isEarphoneOrHeadset = typeStr.contains('headset') ||
                typeStr.contains('headphone') ||
                typeStr.contains('bluetooth') ||
                typeStr.contains('a2dp') ||
                typeStr.contains('usb') ||
                typeStr.contains('hearingaid') ||
                nameStr.contains('earphone') ||
                nameStr.contains('headphone') ||
                nameStr.contains('headset') ||
                nameStr.contains('airpod') ||
                nameStr.contains('bud');

            if (isEarphoneOrHeadset) {
              DALogger.info('SystemMediaSessionManager: Earphone device removed (${device.name}). Pausing song.');
              final c = controller;
              if (c != null && c.status == clean.PlaybackStatus.playing) {
                c.pause();
              }
              break;
            }
          }
        }
        _previousDevices = currentDevices;
      });
    } catch (e, stack) {
      DALogger.error('SystemMediaSessionManager: Earphone disconnect listener setup failed', e, stack);
    }
  }

  static void _setupStateListener() {
    _controllerSubscription?.cancel();
    final c = controller;
    if (c == null) return;

    // Reset tracking variables on new setup
    _lastStatus = null;
    _lastSongId = null;
    _lastIsPlaying = null;
    _lastIsBuffering = null;

    // Listen to changes on PlaybackController
    c.addListener(_onControllerStateChanged);
    _onControllerStateChanged(); // update immediately with current state
  }

  static void _startPositionTimer() {
    _positionTimer?.cancel();
    _positionTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      final activeController = controller;
      if (activeController == null) return;

      final position = activeController.position;
      final song = activeController.currentSong;
      final isPlaying = activeController.status == clean.PlaybackStatus.playing;

      if (isPlaying && song != null && _audioHandler != null) {
        _audioHandler!.updatePlaybackPosition(position, isPlaying);
      }
    });
  }

  static void _stopPositionTimer() {
    _positionTimer?.cancel();
    _positionTimer = null;
  }

  static void _onControllerStateChanged() {
    final c = controller;
    if (c == null) return;

    final song = c.currentSong;
    final isPlaying = c.status == clean.PlaybackStatus.playing;
    final isBuffering = c.status == clean.PlaybackStatus.buffering;

    final songIdChanged = song?.id != _lastSongId;
    final statusChanged = c.status != _lastStatus || isPlaying != _lastIsPlaying || isBuffering != _lastIsBuffering;
    final isSeeking = c.isSeeking;

    if (songIdChanged || statusChanged || isSeeking) {
      _lastSongId = song?.id;
      _lastStatus = c.status;
      _lastIsPlaying = isPlaying;
      _lastIsBuffering = isBuffering;

      if (song != null && _audioHandler != null) {
        final duration = song.duration;
        final position = c.position;

        _audioHandler!.updateMetadata(song, duration);
        _audioHandler!.updatePlaybackState(isPlaying, isBuffering, position);

        if (isPlaying) {
          _startPositionTimer();
        } else {
          _stopPositionTimer();
        }
      } else if (_audioHandler != null) {
        // Stopped / Idle
        _stopPositionTimer();
        _audioHandler!.playbackState.add(_audioHandler!.playbackState.value.copyWith(
          playing: false,
          processingState: AudioProcessingState.idle,
          speed: 0.0,
        ));
      }
    }
  }

  static void dispose() {
    _positionTimer?.cancel();
    _controllerSubscription?.cancel();
    _becomingNoisySubscription?.cancel();
    _interruptionSubscription?.cancel();
    _devicesSubscription?.cancel();
    controller?.removeListener(_onControllerStateChanged);
    unawaited(abandonAudioFocus());
  }
}

/// Audio Handler implementation for audio_service.
class MyAudioHandler extends BaseAudioHandler with QueueHandler, SeekHandler {
  MyAudioHandler() {
    // Emit initial empty state
    playbackState.add(PlaybackState(
      controls: const [],
      systemActions: const {
        MediaAction.seek,
        MediaAction.playPause,
        MediaAction.skipToNext,
        MediaAction.skipToPrevious,
      },
      androidCompactActionIndices: const [0],
      processingState: AudioProcessingState.idle,
      playing: false,
      speed: 0.0,
    ));
  }

  Future<void> updateMetadata(Song song, Duration duration) async {
    Uri? resolvedArtUri;

    if (song.artworkUrl != null && song.artworkUrl!.isNotEmpty) {
      if (song.artworkUrl!.startsWith('http')) {
        resolvedArtUri = Uri.tryParse(song.artworkUrl!);
      } else {
        final file = File(song.artworkUrl!);
        if (await file.exists()) {
          resolvedArtUri = Uri.file(song.artworkUrl!);
        }
      }
    }

    if (resolvedArtUri == null && song.source == 'local') {
      try {
        final audioFile = File(song.id);
        if (await audioFile.exists()) {
          final parentDir = audioFile.parent;
          if (await parentDir.exists()) {
            final commonNames = [
              'cover.jpg', 'cover.png', 'cover.jpeg',
              'folder.jpg', 'folder.png', 'folder.jpeg',
              'albumart.jpg', 'albumart.png', 'albumart.jpeg',
              'album.jpg', 'album.png', 'album.jpeg',
              'art.jpg', 'art.png', 'art.jpeg',
            ];

            File? foundFile;
            for (final name in commonNames) {
              final f = File('${parentDir.path}/$name');
              if (await f.exists()) {
                foundFile = f;
                break;
              }
            }

            if (foundFile == null) {
              await for (final entity in parentDir.list()) {
                if (entity is File) {
                  final filename = entity.path.split('/').last.split('\\').last.toLowerCase();
                  final ext = filename.split('.').last;
                  if (ext == 'jpg' || ext == 'png' || ext == 'jpeg') {
                    if (filename.contains('cover') ||
                        filename.contains('folder') ||
                        filename.contains('albumart') ||
                        filename.contains('album') ||
                        filename.contains('art')) {
                      foundFile = entity;
                      break;
                    }
                  }
                }
              }
            }

            if (foundFile != null) {
              resolvedArtUri = Uri.file(foundFile.path);
            }
          }
        }
      } catch (_) {}
    }

    if (resolvedArtUri == null && !kIsWeb && Platform.isAndroid) {
      resolvedArtUri = Uri.parse('android.resource://com.vikrantruhela.datunes/drawable/ic_notification');
    }

    mediaItem.add(MediaItem(
      id: song.id,
      title: song.title,
      artist: song.artist,
      album: song.album,
      duration: duration,
      artUri: resolvedArtUri,
    ));
  }

  void updatePlaybackState(bool isPlaying, bool isBuffering, Duration position) {
    playbackState.add(playbackState.value.copyWith(
      controls: [
        MediaControl.skipToPrevious,
        if (isPlaying) MediaControl.pause else MediaControl.play,
        MediaControl.skipToNext,
      ],
      systemActions: const {
        MediaAction.seek,
        MediaAction.playPause,
        MediaAction.skipToNext,
        MediaAction.skipToPrevious,
      },
      androidCompactActionIndices: const [0, 1, 2],
      processingState: isBuffering ? AudioProcessingState.buffering : AudioProcessingState.ready,
      playing: isPlaying,
      updatePosition: position,
      speed: isPlaying ? 1.0 : 0.0,
    ));
  }

  void updatePlaybackPosition(Duration position, bool isPlaying) {
    playbackState.add(playbackState.value.copyWith(
      updatePosition: position,
      playing: isPlaying,
      speed: isPlaying ? 1.0 : 0.0,
    ));
  }

  @override
  Future<void> play() async {
    SystemMediaSessionManager.controller?.play();
  }

  @override
  Future<void> pause() async {
    SystemMediaSessionManager.controller?.pause();
  }

  @override
  Future<void> stop() async {
    final c = SystemMediaSessionManager.controller;
    if (c != null) {
      await c.stop();
    }
    SystemMediaSessionManager._stopPositionTimer();
    playbackState.add(playbackState.value.copyWith(
      playing: false,
      processingState: AudioProcessingState.idle,
      controls: const [],
    ));
    await super.stop();
  }

  @override
  Future<void> onTaskRemoved() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final preventAppKilled = prefs.getString('prevent_app_killed') == 'true';
      if (preventAppKilled) {
        DALogger.info('SystemMediaSessionManager: App removed from Recents, but preventAppKilled is enabled. Background service will continue.');
        return;
      }
    } catch (e) {
      DALogger.error('SystemMediaSessionManager: Error checking preventAppKilled setting', e);
    }

    DALogger.info('SystemMediaSessionManager: App removed from Recents. Initiating shutdown.');
    final c = SystemMediaSessionManager.controller;
    if (c != null) {
      await c.stop();
    }
    SystemMediaSessionManager._stopPositionTimer();
    playbackState.add(playbackState.value.copyWith(
      playing: false,
      processingState: AudioProcessingState.idle,
      controls: const [],
    ));
    await stop();
    await super.onTaskRemoved();
  }

  @override
  Future<void> skipToNext() async {
    SystemMediaSessionManager.controller?.next();
  }

  @override
  Future<void> skipToPrevious() async {
    SystemMediaSessionManager.controller?.previous();
  }

  @override
  Future<void> seek(Duration position) async {
    SystemMediaSessionManager.controller?.seek(position);
  }

  @override
  Future<dynamic> customAction(String name, [Map<String, dynamic>? extras]) async {
    if (name == "toggle_favorite") {
      final c = SystemMediaSessionManager.controller;
      if (c != null) {
        final current = c.currentSong;
        final ref = c.ref;
        if (current != null && ref != null) {
          ref.read(libraryManagerProvider.notifier).toggleLikeSong(current);
        }
      }
    }
    return null;
  }
}
