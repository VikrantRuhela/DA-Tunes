import 'dart:async';

/// Manages user-selected master volume independently of temporary audio-focus ducking.
class DuckVolumeController {
  double _masterVolume = 1.0;
  double _duckMultiplier = 1.0;
  bool _isMuted = false;
  Timer? _fadeTimer;
  Completer<void>? _activeCompleter;
  int _fadeToken = 0;

  double get masterVolume => _masterVolume;
  double get duckMultiplier => _duckMultiplier;
  bool get isMuted => _isMuted;

  double get effectiveVolume =>
      _isMuted ? 0.0 : (_masterVolume * _duckMultiplier).clamp(0.0, 1.0);

  void setMasterVolume(double volume) {
    _masterVolume = volume.clamp(0.0, 1.0);
  }

  void setMuted(bool muted) {
    _isMuted = muted;
  }

  void _cancelActiveFade() {
    _fadeToken++;
    _fadeTimer?.cancel();
    _fadeTimer = null;
    final pending = _activeCompleter;
    _activeCompleter = null;
    if (pending != null && !pending.isCompleted) {
      pending.complete();
    }
  }

  Future<void> animateTo(
    double targetMultiplier, {
    required Duration duration,
    required Future<void> Function(double effectiveVolume) onStep,
  }) async {
    final target = targetMultiplier.clamp(0.0, 1.0);
    _cancelActiveFade();
    final token = _fadeToken;

    final start = _duckMultiplier;
    if (duration <= Duration.zero || (target - start).abs() < 0.005) {
      _duckMultiplier = target;
      await onStep(effectiveVolume);
      return;
    }

    const int stepMs = 25;
    final int totalSteps = (duration.inMilliseconds / stepMs).round().clamp(1, 60);
    int step = 0;
    final completer = Completer<void>();
    _activeCompleter = completer;

    _fadeTimer = Timer.periodic(const Duration(milliseconds: stepMs), (timer) {
      if (token != _fadeToken) {
        timer.cancel();
        if (!completer.isCompleted) completer.complete();
        return;
      }

      step++;
      final t = (step / totalSteps).clamp(0.0, 1.0);
      if (t >= 1.0) {
        _duckMultiplier = target;
        unawaited(onStep(effectiveVolume).catchError((_) {}));
        timer.cancel();
        if (_fadeTimer == timer) {
          _fadeTimer = null;
        }
        if (_activeCompleter == completer) {
          _activeCompleter = null;
        }
        if (!completer.isCompleted) completer.complete();
        return;
      }

      final eased = t < 0.5
          ? 4 * t * t * t
          : 1 - ((-2 * t + 2) * (-2 * t + 2) * (-2 * t + 2)) / 2;
      _duckMultiplier = (start + (target - start) * eased).clamp(0.0, 1.0);
      unawaited(onStep(effectiveVolume).catchError((_) {}));
    });

    return completer.future;
  }

  void dispose() {
    _cancelActiveFade();
  }
}
