import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';

import '../core/models.dart' show PlaybackRepeat;
import 'audio_engine.dart';

/// [AudioDeck] on libmpv through media_kit. Used on Windows, where
/// just_audio has no player of its own.
///
/// Talking to mpv directly (rather than through just_audio) lets gapless
/// playback be switched while playing and lets ReplayGain boost quiet
/// tracks past 100% volume.
///
/// media_kit hears from mpv on an event loop. If that loop ever stops, mpv
/// carries on through its playlist on its own while the app hears nothing
/// more, and the screen stays on an old track. A watchdog asks mpv
/// directly (outside media_kit's loop) where it is, and when mpv has moved
/// on unheard, or a command has gone unanswered, it silences the stuck
/// player and carries on in a fresh one at the same track and position.
class MpvDeck implements AudioDeck {
  /// [mpvOptions] are extra mpv properties set at start, such as
  /// `ao: null` in tests.
  MpvDeck({this.mpvOptions = const {}}) {
    _start();
    _watchdog = Timer.periodic(watchdogTick, (_) => _check());
  }

  /// mpv's volume runs to 100 for unity gain, and up to this for
  /// ReplayGain boosts.
  ///
  /// mpv's volume is not linear: it cubes volume / 100 to get the
  /// amplitude, so 50 is 1/8 (-18 dB) and 200 is 8 (+18 dB). [setVolume]
  /// takes a linear level and converts it, so a track tagged -6 dB really
  /// plays 6 dB down rather than 18.
  static const _volumeMax = 200;

  /// How often the watchdog looks.
  @visibleForTesting
  static Duration watchdogTick = const Duration(seconds: 2);

  /// How long mpv can go unheard, while it moves on or a command waits for
  /// its reply, before the player counts as stuck. mpv reports the
  /// position several times a second while playing and answers commands
  /// at once, so this is far beyond anything a healthy player does.
  @visibleForTesting
  static Duration stallAfter = const Duration(seconds: 6);

  final Map<String, String> mpvOptions;
  late Player _player;
  late Future<void> _ready;
  late final Timer _watchdog;
  final _state = StreamController<EngineState>.broadcast();
  final _positions = StreamController<Duration>.broadcast();
  final _durations = StreamController<Duration?>.broadcast();
  final List<StreamSubscription> _subs = [];
  PlaybackRepeat _repeat = PlaybackRepeat.off;
  Duration _pos = Duration.zero;
  Duration? _dur;

  /// The playlist as this deck last set it, and the settings it gave mpv,
  /// for loading a fresh player after a stall.
  final List<Uri> _uris = [];
  bool _gapless = true;
  double _mpvVolume = 100;

  /// Whether the listener wants it playing, so a fresh player picks up
  /// a pause pressed while the old one was stuck.
  bool _wantPlay = false;

  /// Set by [clear]. media_kit keeps its copy of the old playlist after a
  /// stop, so the deck tracks emptiness itself.
  bool _empty = true;

  /// Bumped for each fresh player, so the old one's late reports are
  /// ignored.
  int _generation = 0;

  /// Time since anything was last heard from mpv.
  final _quiet = Stopwatch()..start();

  /// Commands waiting for mpv, each with how long it has been waiting.
  final Set<Stopwatch> _waiting = {};

  /// Completes when a stuck player is replaced, so callers waiting on its
  /// commands carry on.
  Completer<void> _replaced = Completer<void>();
  Future<void>? _recovery;
  bool get _recovering => _recovery != null;
  bool _disposed = false;

  /// How many stuck players this deck has replaced, for tests.
  @visibleForTesting
  int recoveries = 0;

  /// The player in use, for tests.
  @visibleForTesting
  Player get player => _player;

  void _start() {
    final gen = ++_generation;
    _player = Player(
      configuration: const PlayerConfiguration(
        title: 'OAmp',
        // A full track of demuxer cache, so a short network stall does
        // not interrupt playback.
        bufferSize: 64 * 1024 * 1024,
        logLevel: MPVLogLevel.warn,
        // Send commands with mpv's blocking calls. With its async ones,
        // media_kit waits for each reply on the event loop, holding a lock
        // shared by every player, so a stalled loop blocked all commands
        // in all players for good. mpv answers these at once; loading and
        // buffering happen on its own threads.
        async: false,
      ),
    );
    final s = _player.stream;
    void Function(T) heard<T>(void Function(T) f) => (v) {
      if (gen != _generation) return;
      _quiet.reset();
      f(v);
    };
    _subs.addAll([
      s.playing.listen(heard((_) => _emit())),
      s.buffering.listen(heard((_) => _emit())),
      s.completed.listen(heard((_) => _emit())),
      s.playlist.listen(heard((_) => _emit())),
      s.position.listen(
        heard((p) {
          _pos = p;
          if (!_positions.isClosed) _positions.add(p);
        }),
      ),
      s.duration.listen(
        heard((d) {
          _dur = d > Duration.zero ? d : null;
          if (!_durations.isClosed) _durations.add(_dur);
        }),
      ),
    ]);
    _ready = _setUp();
  }

  NativePlayer? get _mpv => _player.platform is NativePlayer
      ? _player.platform as NativePlayer
      : null;

  Future<void> _setUp() async {
    final mpv = _mpv;
    if (mpv == null) return;
    await mpv.setProperty('volume-max', '$_volumeMax');
    for (final e in mpvOptions.entries) {
      await mpv.setProperty(e.key, e.value);
    }
    await _applyGapless(mpv);
  }

  /// Runs [op] on the current player. If the player is found stuck and
  /// replaced meanwhile, returns then instead of waiting forever.
  Future<void> _run(Future<void> Function(Player p) op) {
    // Commands sent while a fresh player is being set up go to it after.
    final recovery = _recovery;
    if (recovery != null) return recovery.then((_) => _run(op));
    final replaced = _replaced.future;
    final waited = Stopwatch()..start();
    _waiting.add(waited);
    final done = op(_player).whenComplete(() => _waiting.remove(waited));
    return Future.any([done, replaced]);
  }

  void _emit() {
    if (_state.isClosed) return;
    final s = _player.state;
    final last = s.playlist.medias.length - 1;
    final index = currentIndex;
    // mpv reports "completed" at the end of every file; the queue is only
    // finished at the end of the last one with repeat off.
    final completed =
        s.completed && index == last && _repeat == PlaybackRepeat.off;
    _state.add(
      EngineState(
        playing: s.playing && !completed,
        buffering: s.buffering,
        completed: completed,
        currentIndex: index,
      ),
    );
  }

  List<Media> _media(List<Uri> uris) => [
    for (final u in uris) Media(u.toString()),
  ];

  @override
  Stream<EngineState> get stateStream => _state.stream;

  /// Not reported on Windows, so [MixingEngine] never retries there and
  /// playback behaves as it always has.
  @override
  Stream<Object> get errors => const Stream.empty();
  @override
  Stream<Duration> get positionStream => _positions.stream;
  @override
  Stream<Duration?> get durationStream => _durations.stream;
  @override
  Duration get position => _pos;
  @override
  Duration? get duration => _dur;
  @override
  int? get currentIndex => _empty || _player.state.playlist.medias.isEmpty
      ? null
      : _player.state.playlist.index;
  @override
  bool get playing => _player.state.playing;
  @override
  double get maxVolume => math.pow(_volumeMax / 100, 3).toDouble();

  /// The slider has always set mpv's volume directly, so it keeps mpv's
  /// cubic feel: the same slider position sounds the same as before.
  @override
  double sliderLevel(double volume) => math.pow(volume, 3).toDouble();

  /// mpv's volume property for a linear amplitude [level].
  static double mpvVolume(double level) =>
      (100 * math.pow(math.max(level, 0), 1 / 3))
          .clamp(0, _volumeMax)
          .toDouble();

  @override
  Future<void> setQueue(
    List<Uri> uris, {
    int initialIndex = 0,
    Duration initialPosition = Duration.zero,
  }) async {
    _uris
      ..clear()
      ..addAll(uris);
    _wantPlay = false;
    await _ready;
    await _load(_player, uris, initialIndex, initialPosition, _run);
  }

  /// Opens [uris] paused in [player] at [index], [position]. [run] sends
  /// each command: [_run] normally, or straight to the fresh player while
  /// recovering.
  Future<void> _load(
    Player player,
    List<Uri> uris,
    int index,
    Duration position,
    Future<void> Function(Future<void> Function(Player p) op) run,
  ) async {
    _pos = Duration.zero;
    _empty = uris.isEmpty;
    // mpv cannot seek until the file is open, which is when it learns the
    // duration, so listen for that before opening.
    final opened = position > Duration.zero && uris.isNotEmpty
        ? player.stream.duration
              .firstWhere((d) => d > Duration.zero)
              .timeout(const Duration(seconds: 15))
        : null;
    await run((p) => p.open(Playlist(_media(uris), index: index), play: false));
    if (opened == null) return;
    try {
      await opened;
    } catch (_) {
      return; // Not opened in time; start from the top instead.
    }
    if (!identical(player, _player)) return;
    _pos = position;
    await run((p) => p.seek(position));
  }

  @override
  Future<void> addAll(List<Uri> uris) async {
    if (_empty) return setQueue(uris);
    _uris.addAll(uris);
    for (final m in _media(uris)) {
      await _run((p) => p.add(m));
    }
  }

  @override
  Future<void> insertAll(int index, List<Uri> uris) async {
    if (_empty) return setQueue(uris);
    _uris.insertAll(math.min(index, _uris.length), uris);
    var at = index;
    for (final m in _media(uris)) {
      final target = at;
      await _run((p) async {
        await p.add(m);
        final last = p.state.playlist.medias.length - 1;
        // mpv's playlist-move puts the entry before the one at [target].
        if (target < last) await p.move(last, target);
      });
      at++;
    }
  }

  @override
  Future<void> removeAt(int index) async {
    if (index >= 0 && index < _uris.length) _uris.removeAt(index);
    await _run((p) => p.remove(index));
    if (_player.state.playlist.medias.isEmpty) _empty = true;
  }

  /// mpv removes one entry at a time; from the end, so the indexes of the
  /// ones still to go don't move.
  @override
  Future<void> removeRange(int start, int end) async {
    if (start >= 0 && start < end && end <= _uris.length) {
      _uris.removeRange(start, end);
    }
    for (var i = end - 1; i >= start; i--) {
      await _run((p) => p.remove(i));
    }
    if (_player.state.playlist.medias.isEmpty) _empty = true;
  }

  @override
  Future<void> move(int from, int to) {
    if (from >= 0 && from < _uris.length && to >= 0 && to < _uris.length) {
      _uris.insert(to, _uris.removeAt(from));
    }
    // The entry should end up at [to]; mpv inserts before the entry at
    // its target, which is one further along when moving down.
    return _run((p) => p.move(from, from < to ? to + 1 : to));
  }

  @override
  Future<void> clear() async {
    _empty = true;
    _wantPlay = false;
    _uris.clear();
    await _run((p) => p.stop());
    _emit();
  }

  @override
  Future<void> play() {
    _wantPlay = true;
    return _run((p) => p.play());
  }

  @override
  Future<void> pause() {
    _wantPlay = false;
    return _run((p) => p.pause());
  }

  @override
  Future<void> seek(Duration position, {int? index}) async {
    if (index != null && index != currentIndex) {
      if (playing) {
        await _run((p) => p.jump(index));
      } else {
        // jump() would start playback; moving the position stays paused.
        await _run((p) async {
          final mpv = p.platform;
          if (mpv is NativePlayer) {
            await mpv.setProperty('playlist-pos', '$index');
          }
        });
      }
      _pos = position;
      if (position > Duration.zero) await _run((p) => p.seek(position));
      return;
    }
    _pos = position;
    await _run((p) => p.seek(position));
  }

  @override
  Future<void> next() => _run((p) => p.next());
  @override
  Future<void> previous() => _run((p) => p.previous());

  @override
  Future<void> setRepeatMode(PlaybackRepeat mode) {
    _repeat = mode;
    return _run((p) => p.setPlaylistMode(_playlistMode));
  }

  PlaylistMode get _playlistMode => switch (_repeat) {
    PlaybackRepeat.off => PlaylistMode.none,
    PlaybackRepeat.all => PlaylistMode.loop,
    PlaybackRepeat.one => PlaylistMode.single,
  };

  @override
  Future<void> setVolume(double volume) {
    _mpvVolume = mpvVolume(volume);
    final v = _mpvVolume;
    return _run((p) => p.setVolume(v));
  }

  @override
  Future<void> setGapless(bool enabled) async {
    _gapless = enabled;
    final mpv = _mpv;
    if (mpv == null) return;
    await _run((_) => _applyGapless(mpv));
  }

  Future<void> _applyGapless(NativePlayer mpv) async {
    // prefetch-playlist opens the next stream before the current one ends,
    // which is what removes the gap for network streams; gapless-audio
    // keeps the audio output open across the change.
    await mpv.setProperty('prefetch-playlist', _gapless ? 'yes' : 'no');
    await mpv.setProperty('gapless-audio', _gapless ? 'weak' : 'no');
  }

  /// Reads a property straight from mpv. This doesn't go through
  /// media_kit's event loop or command lock, so it still answers while
  /// they are stuck.
  Future<String?> _read(NativePlayer mpv, String name) async {
    try {
      final v = await mpv.getProperty(name, waitForInitialization: false);
      return v.isEmpty ? null : v;
    } catch (_) {
      return null;
    }
  }

  Future<void> _check() async {
    if (_recovering || _disposed || _quiet.elapsed < stallAfter) return;
    final mpv = _mpv;
    if (mpv == null) return;
    final waiting = _waiting.any((w) => w.elapsed >= stallAfter);
    var moved = false;
    if (!waiting && !_empty) {
      final pos = double.tryParse(await _read(mpv, 'time-pos') ?? '');
      final at = int.tryParse(await _read(mpv, 'playlist-pos') ?? '');
      moved =
          (pos != null &&
              (pos - _pos.inMilliseconds / 1000).abs() >
                  stallAfter.inSeconds / 2) ||
          (at != null && at >= 0 && at != _player.state.playlist.index);
    }
    if (waiting || moved) await recover();
  }

  /// Replaces a stuck player with a fresh one at the same track and
  /// position, and silences the stuck one.
  @visibleForTesting
  Future<void> recover() async {
    if (_recovering || _disposed) return;
    final done = Completer<void>();
    _recovery = done.future;
    try {
      await _recover();
    } catch (e) {
      debugPrint('Player: recovering from a stall failed: $e');
    } finally {
      _recovery = null;
      done.complete();
    }
  }

  Future<void> _recover() async {
    final old = _player;
    final oldMpv = _mpv;
    var index = 0;
    var position = Duration.zero;
    if (oldMpv != null) {
      final at = int.tryParse(await _read(oldMpv, 'playlist-pos') ?? '');
      final secs = double.tryParse(await _read(oldMpv, 'time-pos') ?? '');
      final file = at == null || at < 0
          ? null
          : await _read(oldMpv, 'playlist/$at/filename');
      index = _matchIndex(file, at ?? 0);
      if (secs != null && secs > 0) {
        position = Duration(milliseconds: (secs * 1000).round());
      }
      // Silence it and let go of its stream. These are set straight on
      // mpv, so they work while media_kit is stuck.
      for (final (k, v) in [('pause', 'yes'), ('playlist-pos', '-1')]) {
        try {
          await oldMpv.setProperty(k, v, waitForInitialization: false);
        } catch (_) {}
      }
    }
    debugPrint(
      'Player: mpv stopped reporting (quiet ${_quiet.elapsed.inSeconds}s, '
      '${_waiting.length} commands waiting); reopening entry $index at '
      '${position.inSeconds}s',
    );
    recoveries++;
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
    _waiting.clear();
    // Frees it if it ever comes unstuck; otherwise this never finishes.
    unawaited(old.dispose().then((_) {}, onError: (Object _) {}));
    _start();
    _quiet.reset();
    final replaced = _replaced;
    _replaced = Completer<void>();
    replaced.complete();
    await _ready;
    final p = _player;
    await p.setVolume(_mpvVolume);
    await p.setPlaylistMode(_playlistMode);
    if (_uris.isEmpty) {
      _empty = true;
      _emit();
      return;
    }
    final uris = List.of(_uris);
    await _load(
      p,
      uris,
      index.clamp(0, uris.length - 1),
      position,
      (op) => op(p),
    );
    // A pause pressed while it was stuck holds.
    if (_wantPlay && identical(p, _player)) await p.play();
  }

  /// Where the file mpv was on sits in the deck's playlist. Commands that
  /// never reached the stuck player can leave its playlist different, so
  /// the file is looked up, nearest to where mpv had it.
  int _matchIndex(String? file, int at) {
    if (file != null) {
      int? best;
      for (var i = 0; i < _uris.length; i++) {
        if (_uris[i].toString() != file) continue;
        if (best == null || (i - at).abs() < (best - at).abs()) best = i;
      }
      if (best != null) return best;
    }
    return at;
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    _watchdog.cancel();
    for (final s in _subs) {
      await s.cancel();
    }
    await _state.close();
    await _positions.close();
    await _durations.close();
    await _player.dispose();
  }
}
