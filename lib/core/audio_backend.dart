import 'dart:async';
import 'dart:io';

import 'package:just_audio/just_audio.dart';
// `PlayerState` just_audio tarafında kullanılıyor; media_kit'teki aynı isimli
// modeli gizliyoruz.
import 'package:media_kit/media_kit.dart' hide PlayerState;

/// Platform-bağımsız oynatıcı durumu. `audio_service` eşlemesi çalar tarafında
/// yapılır; backend yalnızca kendi motorunun durumunu bildirir.
enum PlaybackStatus { idle, loading, buffering, ready, completed }

/// `PlayerController` tarafından kullanılan asgari ses motoru sözleşmesi.
///
/// Android/iOS: just_audio (ExoPlayer / AVPlayer).
/// Linux: media_kit + libmpv. just_audio'nun Linux implementasyonu yok;
/// doğrudan kullanıldığında `MissingPluginException` ve "parça oynatılamadı"
/// hatası oluşuyordu.
abstract class AudioBackend {
  Stream<bool> get playingStream;
  Stream<Duration> get positionStream;
  Stream<Duration?> get durationStream;
  Stream<PlaybackStatus> get statusStream;
  Stream<Object> get errorStream;

  bool get playing;
  Duration get position;
  Duration get buffered;
  Duration? get duration;
  double get speed;
  double get volume;
  PlaybackStatus get status;

  Future<void> open(
    Uri uri, {
    required Map<String, String> headers,
    Duration? initialPosition,
    Object? tag,
  });

  /// Kaynağı açar açmaz `play()` kuyruğa alır. Dokunma→ses gecikmesinde
  /// `open()` sonrası ayrı `play()` çağrısı gereksiz tur yapıyordu.
  Future<void> openAndPlay(
    Uri uri, {
    required Map<String, String> headers,
    Duration? initialPosition,
    Object? tag,
  }) async {
    await open(
      uri,
      headers: headers,
      initialPosition: initialPosition,
      tag: tag,
    );
    await play();
  }

  /// Dokunmadan önce görünen parçanın ilk saniyesini arka planda tamponlar.
  /// `true`: parça tamponlandı ya da hazırlığı sürüyor (tekrar deneme gerekmez).
  /// `false`: hazırlık planlanamadı/boş tampon; URI tazelenip bir kez denenebilir.
  /// Varsayılan olarak desteklenmez; platform motoru hazırlık yapabilirse
  /// geçersiz kılar.
  Future<bool> prepare(
    Uri uri, {
    required Map<String, String> headers,
    Duration? initialPosition,
    Object? tag,
    String? poolKey,
  }) async => false;

  /// Hazırlanmış parça dokunulduysa tamponu sıfırlamadan çalar. `false`
  /// dönerse normal [openAndPlay] yolu kullanılır.
  Future<bool> openAndPlayIfPrepared(
    Uri uri, {
    required Map<String, String> headers,
    Duration? initialPosition,
    Object? tag,
    String? poolKey,
  }) async =>
      false;

  /// 403/expired URI sonrası hazır tamponu düşürür; sonraki açılış taze URI
  /// ile yapılır. Hazırlık desteklemeyen motorlarda no-op.
  void dropPrepared(String key) {}

  Future<void> setVolume(double value);

  /// Oda senkronunda küçük konum farklarını yumuşatmak için hız ayarı.
  Future<void> setSpeed(double value);
  Future<void> play();
  Future<void> pause();
  Future<void> seek(Duration position);
  Future<void> applyEqualizer(bool enabled, String preset);

  /// Android equalizer efekt motoru bazı cihazlarda açılamaz; bu durumda
  /// etkisiz modda devam etmek için equalizer'ı kalıcı kapat.
  Future<void> disableEqualizerEffects() async {}
}

AudioBackend createAudioBackend() =>
    Platform.isLinux ? MediaKitAudioBackend() : JustAudioBackend();

/// Preset kazançları (dB). Android zinciri ve libmpv `af` zinciri aynı eğriyi
/// kullanır; 'normal'/'flat' düz kalır.
List<double> equalizerGains(String preset) => switch (preset) {
      'flat' || 'normal' => [0, 0, 0, 0, 0],
      'bass' => [8, 5, 0, -1, 1],
      'treble' => [-1, 0, 2, 6, 8],
      'vocal' => [-2, 1, 5, 3, 0],
      _ => [0, 0, 0, 0, 0],
    };

class JustAudioBackend implements AudioBackend {
  // Aktif motor + dokunma öncesi tamponlanmış motor havuzu. Hazır parça
  // seçildiğinde o motor aktife geçer; yeni akışın ilk paketini beklemeden
  // ses anında başlar. Farklı kartların hazırlığı birbirini iptal etmez.
  late AudioPlayer _active;
  final Map<String, AudioPlayer> _pool = <String, AudioPlayer>{};
  final Set<String> _preparing = <String>{};
  final Map<String, int> _tokens = <String, int>{};
  final Map<String, DateTime> _preparedAt = <String, DateTime>{};
  static const int _maxPrepared = 10;
  static const Duration _preparedTtl = Duration(minutes: 10);
  // Hazır motor geçişinde nadir kullanılan setSpeed native çağrısı bazı
  // cihazlarda takılabiliyor; kısa üst sınırla beklenir, play() bloklanmaz.
  static const Duration _switchTimeout = Duration(milliseconds: 300);
  // just_audio.play() `playing` true iken no-op'tur. Yeni kaynağın load()
  // komutu native motora gittikten sonra bayrağı kısa süreliğine false yapıp
  // play() çağrısıyla gerçek native play komutu gönderilir. Bu yüzden tampon
  // bitimi beklenmez; ilk paketle ses başlar.
  static const Duration _playCommandDelay = Duration(milliseconds: 20);
  final Map<AudioPlayer, AndroidEqualizer> _equalizers =
      <AudioPlayer, AndroidEqualizer>{};
  bool _equalizerBroken = false;

  final StreamController<bool> _playing = StreamController<bool>.broadcast();
  final StreamController<Duration> _position =
      StreamController<Duration>.broadcast();
  final StreamController<Duration?> _duration =
      StreamController<Duration?>.broadcast();
  final StreamController<PlaybackStatus> _status =
      StreamController<PlaybackStatus>.broadcast();
  final StreamController<Object> _errors = StreamController<Object>.broadcast();
  Duration? _currentDuration;

  JustAudioBackend() {
    _active = _newPlayer();
    _bind(_active);
  }

  AudioPlayer _newPlayer() {
    AndroidEqualizer? equalizer;
    final player = Platform.isAndroid && !_equalizerBroken
        ? () {
            // Ekolayzer yalnızca Android zincirine eklenir; kapalıyken efekt
            // takılırsa bazı cihazlarda çizirti/underrun oluşuyordu.
            equalizer = AndroidEqualizer();
            return AudioPlayer(
              audioPipeline: AudioPipeline(androidAudioEffects: [equalizer!]),
              // Hazırlığı play()'e bırakır: setAudioSource tamponu beklemeden
              // döner, ilk ses karesi gelmeden önce oturum PLAYING'e geçer.
              useLazyPreparation: true,
              // just_audio varsayılan olarak header'ları 127.0.0.1 üzerinden
              // düz metin proxy ile gönderir. NSC cleartext kapalı olduğu için
              // bu, her parçada "Source error" üretiyordu. Android ExoPlayer
              // ve iOS AVPlayer header'ları doğrudan destekliyor.
              useProxyForRequestHeaders: false,
            );
          }()
        : AudioPlayer(
            useLazyPreparation: true,
            useProxyForRequestHeaders: false,
          );
    final eq = equalizer;
    if (eq != null) _equalizers[player] = eq;
    return player;
  }

  /// Yalnızca aktif motorun olayları dışarıya taşınır. Yedek motor tamponlanırken
  /// ürettiği konum/hata olayları arayüzü bozmasın.
  void _bind(AudioPlayer player) {
    player.playingStream.listen((value) {
      if (identical(player, _active)) _playing.add(value);
    });
    player.positionStream.listen((value) {
      if (identical(player, _active)) _position.add(value);
    });
    player.durationStream.listen((value) {
      if (identical(player, _active)) {
        _currentDuration = value;
        _duration.add(value);
      }
    });
    player.playerStateStream.listen((state) {
      if (identical(player, _active)) _status.add(_mapState(state));
    });
    player.playbackEventStream.listen(
      (_) {},
      onError: (Object error, StackTrace _) {
        if (identical(player, _active)) _errors.add(error);
      },
    );
  }

  String _prepareKey(Uri uri, Duration? initialPosition) =>
      '${uri.toString()}@${initialPosition?.inMilliseconds ?? 0}';

  @override
  Stream<bool> get playingStream => _playing.stream;

  @override
  Stream<Duration> get positionStream => _position.stream;

  @override
  Stream<Duration?> get durationStream => _duration.stream;

  @override
  Stream<PlaybackStatus> get statusStream => _status.stream;

  @override
  Stream<Object> get errorStream => _errors.stream;

  @override
  bool get playing => _active.playing;

  @override
  Duration get position => _active.position;

  @override
  Duration get buffered => _active.bufferedPosition;

  @override
  Duration? get duration => _currentDuration;

  @override
  double get speed => _active.speed;

  @override
  double get volume => _active.volume;

  @override
  PlaybackStatus get status => _mapState(_active.playerState);

  static PlaybackStatus _mapState(PlayerState state) =>
      switch (state.processingState) {
        ProcessingState.idle => PlaybackStatus.idle,
        ProcessingState.loading => PlaybackStatus.loading,
        ProcessingState.buffering => PlaybackStatus.buffering,
        ProcessingState.ready => PlaybackStatus.ready,
        ProcessingState.completed => PlaybackStatus.completed,
      };

  @override
  Future<void> open(
    Uri uri, {
    required Map<String, String> headers,
    Duration? initialPosition,
    Object? tag,
  }) =>
      _active.setAudioSource(
        AudioSource.uri(uri, headers: headers, tag: tag),
        initialPosition: initialPosition,
        preload: false,
      );

  bool _current(String key, int token) => _tokens[key] == token;

  void _dropPrepared(String key, AudioPlayer player) {
    _pool.remove(key);
    _preparedAt.remove(key);
    _equalizers.remove(player);
    unawaited(player.dispose().catchError((Object _) {}));
  }

  @override
  void dropPrepared(String key) {
    final player = _pool[key];
    if (player != null) _dropPrepared(key, player);
    _preparedAt.remove(key);
    // Devam eden hazırlık bayattır; yeni URI için token sıfırlanır.
    _tokens.remove(key);
    _preparing.remove(key);
  }

  /// Görünen parçanın ilk saniyesini ayrı bir motorla arka planda tamponlar.
  /// Mikrofon sessiz tutulur; kullanıcı dokunana kadar duyulmaz.
  @override
  Future<bool> prepare(
    Uri uri, {
    required Map<String, String> headers,
    Duration? initialPosition,
    Object? tag,
    String? poolKey,
  }) async {
    // URI, her çözümde yeniden imzalanabiliyor. Havuz anahtarı parça ID'si
    // ise dokunma anında imza değişse bile tampon bulunur.
    final key = poolKey ?? _prepareKey(uri, initialPosition);
    // Havuzda/devam eden hazırlıkta olan parça zaten hızlı açılır; "başarısız"
    // sayıp URI'yi düşürmek gereksiz ağ trafiği ve 403 riski yaratıyordu.
    if (_pool.containsKey(key) || _preparing.contains(key)) return true;
    final now = DateTime.now();
    for (final entry in _preparedAt.entries.toList(growable: false)) {
      if (now.difference(entry.value) <= _preparedTtl) continue;
      final stale = _pool[entry.key];
      if (stale != null) {
        _dropPrepared(entry.key, stale);
      } else {
        _preparedAt.remove(entry.key);
      }
    }
    // Havuz doluysa en eski tamponu atıp yeni parçaya yer aç. Aksi halde
    // feed'den gelen ilk 10 kart havuzu kilitliyor, çalınan parçanın
    // sıradaki parçası hiçbir zaman hazırlanamıyordu.
    if (_pool.length >= _maxPrepared) {
      final candidates = _preparedAt.entries
          .where((entry) => _pool[entry.key] != null)
          .toList(growable: false)
        ..sort((a, b) => a.value.compareTo(b.value));
      if (candidates.isNotEmpty) {
        _dropPrepared(candidates.first.key, _pool[candidates.first.key]!);
      }
    }
    if (_preparing.length >= _maxPrepared) return false;
    final token = (_tokens[key] ?? 0) + 1;
    _tokens[key] = token;
    _preparing.add(key);
    final player = _newPlayer();
    _bind(player);
    try {
      // Volume 1 ile hazırla: load() tamponlar, play() çağrılmadığı için ses
      // çıkmaz. Geçişte setVolume(1) native kuyruğu 8-15 sn takılıp ilk sesi
      // geciktiriyordu; o yüzden hazır motoru sessiz tutmak için volume'u
      // dokunma anında değiştirmek yerine burada bırakıyoruz.
      await player.setAudioSource(
        AudioSource.uri(uri, headers: headers, tag: tag),
        initialPosition: initialPosition,
        preload: false,
      );
      if (!_current(key, token)) return false;
      // load() kaynağı çalmadan getirmeye başlar; play()'den farklı olarak
      // mikrofona ses gitmez.
      await player
          .load()
          .timeout(const Duration(milliseconds: 1200), onTimeout: () => null);
      if (!_current(key, token)) return false;
      const need = Duration(milliseconds: 700);
      final deadline = DateTime.now().add(const Duration(milliseconds: 1500));
      while (
          player.bufferedPosition < need && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        if (!_current(key, token)) return false;
      }
      if (player.bufferedPosition <= Duration.zero) return false;
      await player.pause();
      if (_current(key, token)) {
        _pool[key] = player;
        _preparedAt[key] = DateTime.now();
        return true;
      }
    } catch (_) {
    } finally {
      _preparing.remove(key);
      if (_tokens[key] == token) _tokens.remove(key);
      if (!_pool.containsKey(key)) {
        _preparedAt.remove(key);
        _equalizers.remove(player);
        unawaited(player.dispose().catchError((Object _) {}));
      }
    }
    return false;
  }

  @override
  Future<bool> openAndPlayIfPrepared(
    Uri uri, {
    required Map<String, String> headers,
    Duration? initialPosition,
    Object? tag,
    String? poolKey,
  }) async {
    final key = poolKey ?? _prepareKey(uri, initialPosition);
    final incoming = _pool.remove(key);
    final preparedAt = _preparedAt.remove(key);
    _tokens.remove(key);
    if (incoming == null) return false;
    // Havuzdayken kaynak hata veren/sonlanan bir motor `completed` durumunda
    // kalabilir. Aktif motora yükseltilirse bu bayat sinyal otomatik parça
    // geçişi tetikler. Süresi dolan imzalı URI'nin tamponu da bayattır.
    final expired = preparedAt == null ||
        DateTime.now().difference(preparedAt) > _preparedTtl;
    if (expired || _mapState(incoming.playerState) == PlaybackStatus.completed) {
      _equalizers.remove(incoming);
      unawaited(incoming.dispose().catchError((Object _) {}));
      return false;
    }
    final outgoing = _active;
    final speed = outgoing.speed;
    // Referansı önce değiştir: yeni motordan gelecek ilk olaylar arayüze
    // doğru aktif motor olarak yansır.
    _active = incoming;
    _currentDuration = incoming.duration;
    _duration.add(_currentDuration);
    // Hazır motor zaten volume 1 ile park edildi. Burada setVolume çağrısı
    // yapılmaz: native kuyruk takılırsa ilk ses 8-15 sn gecikiyordu. Hız
    // ayarı play()'den sonra ve bloklamadan uygulanır.
    unawaited(outgoing.pause().catchError((Object _) {}).whenComplete(
        () => unawaited(outgoing.dispose().catchError((Object _) {}))));
    _equalizers.remove(outgoing);
    unawaited(incoming.play().catchError((Object e, StackTrace st) {
      if (!_errors.isClosed) _errors.add(e);
    }));
    if ((speed - 1.0).abs() > 0.001) {
      unawaited(incoming
          .setSpeed(speed)
          .timeout(_switchTimeout)
          .catchError((Object _) {}));
    }
    return true;
  }

  @override
  Future<void> openAndPlay(
    Uri uri, {
    required Map<String, String> headers,
    Duration? initialPosition,
    Object? tag,
  }) async {
    // setVolume native çağrısı bazı cihazlarda takılabiliyor; dokunmayı
    // bloklamaz. Hata errorStream'e iletilir, controller kurtarma yapar.
    void forward(Object e, StackTrace _) {
      if (!_errors.isClosed) _errors.add(e);
    }

    // Zaten 1 ise gereksiz native çağrı yapılmaz; method channel kuyruğu
    // bazı cihazlarda 8-15 sn takılıp ilk sesi geciktiriyordu.
    if ((_active.volume - 1.0).abs() > 0.001) {
      unawaited(_active.setVolume(1).catchError(forward));
    }

    // just_audio 0.10: kaynak değişirken `playing` true kalırsa sonraki
    // play() bir önceki parçaya ait olarak görülüp native komut göndermez;
    // arayüz PLAYING gösterirken ses gelmez. preload:true yüklemeyi aktif
    // motorda başlatır. load() komutu native motora gittikten sonra pause()
    // bayrağı anında false yapar; hemen ardından play() gerçek native play
    // komutunu gönderir. Tampon bitimi beklenmez, ilk paketle ses başlar.
    final sourceReady = _active.setAudioSource(
      AudioSource.uri(uri, headers: headers, tag: tag),
      initialPosition: initialPosition,
      preload: true,
    );
    unawaited(sourceReady.catchError(forward));
    await Future<void>.delayed(_playCommandDelay);
    unawaited(_active.pause().catchError((Object _, StackTrace __) {}));
    await play();
  }

  @override
  Future<void> setVolume(double value) => _active.setVolume(value);

  @override
  Future<void> setSpeed(double value) => _active.setSpeed(value);

  @override
  Future<void> play() async {
    // just_audio'da play() Future'ı parça bitene/pause olana kadar tamamlanmaz.
    // Komutu hemen iletip çalar akışını bloklamayız; başlatma hatasını
    // errorStream'e iletiriz ki controller takılı kalmasın.
    unawaited(_active.play().catchError((Object e, StackTrace st) {
      if (!_errors.isClosed) _errors.add(e);
    }));
  }

  @override
  Future<void> pause() => _active.pause();

  @override
  Future<void> seek(Duration position) => _active.seek(position);

  @override
  Future<void> applyEqualizer(bool enabled, String preset) async {
    // Havuz hazırlığı/dispose işlemleri await aralığında _equalizers'ı
    // değiştirebiliyor. Canlı haritayı gezmek "Concurrent modification"
    // hatası veriyordu; anlık görüntü üzerinde çalışılır.
    final targets = _equalizers.values.toList(growable: false);
    for (final eq in targets) {
      try {
        await eq.setEnabled(enabled);
        if (!enabled) continue;
        final bands = (await eq.parameters).bands;
        if (bands.isEmpty) continue;
        final gains = equalizerGains(preset);
        for (var i = 0; i < bands.length; i++) {
          await bands[i].setGain(gains[i % gains.length]);
        }
      } catch (_) {}
    }
  }

  @override
  Future<void> disableEqualizerEffects() async {
    if (_equalizerBroken) return;
    _equalizerBroken = true;
    _equalizers.clear();
    // Havuzdaki motorlar equalizer içeriyor olabilir; temizle.
    for (final entry in _pool.entries.toList(growable: false)) {
      final player = entry.value;
      _pool.remove(entry.key);
      _preparedAt.remove(entry.key);
      _preparing.remove(entry.key);
      unawaited(player.dispose().catchError((Object _) {}));
    }
    // Aktif motoru equalizer'sız yeniden oluştur. Kaynak PlayerController
    // tarafından retry/open yoluyla tekrar kurulur.
    final old = _active;
    _active = _newPlayer();
    _bind(_active);
    unawaited(old.dispose().catchError((Object _) {}));
  }
}

/// Linux ses motoru. `media_kit_libs_linux` paketi libmpv binary'sini
/// bundle'a koyar; harici mpv kurulumu gerekmez.
class MediaKitAudioBackend implements AudioBackend {
  @override
  void dropPrepared(String key) {}

  late final Player _player;
  final StreamController<PlaybackStatus> _status =
      StreamController<PlaybackStatus>.broadcast();
  final StreamController<Object> _errors = StreamController<Object>.broadcast();

  MediaKitAudioBackend() {
    MediaKit.ensureInitialized();
    _player = Player();

    _player.stream.playing.listen((_) => _emitStatus());
    _player.stream.buffering.listen((_) => _emitStatus());
    _player.stream.duration.listen((_) => _emitStatus());
    _player.stream.completed.listen((done) {
      if (done) {
        _status.add(PlaybackStatus.completed);
      } else {
        _emitStatus();
      }
    });
    _player.stream.error.listen((message) => _errors.add(message));

    // Parçalar arası ses seviyesi farkı (özellikle YouTube akışları) bazı
    // şarkıları duyulmaz kılıyordu. ReplayGain her parçada normalize edilir.
    unawaited(() async {
      try {
        await _setMpvProperty('audio-replay-gain-mode', 'track');
      } catch (_) {}
    }());
  }

  /// `Player.platform` yalnızca PlatformPlayer sözleşmesini açığa çıkarır;
  /// mpv özellikleri NativePlayer üzerinden ayarlanır.
  NativePlayer? get _nativePlayer {
    final platform = _player.platform;
    return platform is NativePlayer ? platform : null;
  }

  Future<void> _setMpvProperty(String name, String value) async {
    final native = _nativePlayer;
    if (native == null) return;
    await (native as dynamic).setProperty(name, value);
  }

  void _emitStatus() {
    if (!_status.isClosed) _status.add(_currentStatus);
  }

  PlaybackStatus get _currentStatus {
    final state = _player.state;
    if (state.completed) return PlaybackStatus.completed;
    if (state.buffering) return PlaybackStatus.buffering;
    if (state.playlist.medias.isEmpty) return PlaybackStatus.idle;
    return PlaybackStatus.ready;
  }

  @override
  Stream<bool> get playingStream => _player.stream.playing;

  @override
  Stream<Duration> get positionStream => _player.stream.position;

  @override
  Stream<Duration?> get durationStream =>
      _player.stream.duration.map<Duration?>((d) => d);

  @override
  Stream<PlaybackStatus> get statusStream => _status.stream;

  @override
  Stream<Object> get errorStream => _errors.stream;

  @override
  bool get playing => _player.state.playing;

  @override
  Duration get position => _player.state.position;

  @override
  Duration get buffered => _player.state.buffer;

  @override
  Duration? get duration => _player.state.duration;

  @override
  double get speed => _player.state.rate;

  @override
  double get volume => _player.state.volume / 100;

  @override
  PlaybackStatus get status => _currentStatus;

  @override
  Future<void> open(
    Uri uri, {
    required Map<String, String> headers,
    Duration? initialPosition,
    Object? tag,
  }) async {
    // just_audio 0..1, libmpv 0..100 kullanır. Kaynak değişiminden önce
    // gain'i sabitle; aksi halde ilk parça sessiz açılabiliyordu.
    await _player.setVolume(100);
    await _player.open(
      Media(
        uri.toString(),
        httpHeaders: headers,
        start: initialPosition,
      ),
      play: false,
    );
  }

  @override
  Future<void> openAndPlay(
    Uri uri, {
    required Map<String, String> headers,
    Duration? initialPosition,
    Object? tag,
  }) async {
    await open(
      uri,
      headers: headers,
      initialPosition: initialPosition,
      tag: tag,
    );
    await play();
  }

  // libmpv ikinci motorla tampon hazırlamıyor; normal açılış yolu kullanılır.
  @override
  Future<bool> prepare(
    Uri uri, {
    required Map<String, String> headers,
    Duration? initialPosition,
    Object? tag,
    String? poolKey,
  }) async => false;

  @override
  Future<bool> openAndPlayIfPrepared(
    Uri uri, {
    required Map<String, String> headers,
    Duration? initialPosition,
    Object? tag,
    String? poolKey,
  }) async =>
      false;

  @override
  Future<void> setVolume(double value) =>
      _player.setVolume(value.clamp(0.0, 1.0).toDouble() * 100);

  @override
  Future<void> setSpeed(double value) =>
      _player.setRate(value.clamp(0.5, 2.0).toDouble());

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> seek(Duration position) => _player.seek(position);

  @override
  Future<void> applyEqualizer(bool enabled, String preset) async {
    try {
      await _setMpvProperty('audio-replay-gain-mode', 'track');
      if (!enabled) {
        await _setMpvProperty('af', '');
        await _player.setVolume(100);
        return;
      }

      // libmpv, FFmpeg `equalizer` filtresini `lavfi=[...]` ile uygular.
      // Beş bant: bas, alt-orta, orta, üst-orta, tiz.
      const frequencies = <int>[100, 400, 1600, 6000, 12000];
      final gains = equalizerGains(preset);
      final filters = <String>[
        for (var i = 0; i < frequencies.length; i++)
          'equalizer=f=${frequencies[i]}:t=q:w=1:g=${gains[i % gains.length]}',
      ];
      await _setMpvProperty('af', 'lavfi=[${filters.join(',')}]');
      await _player.setVolume(100);
    } catch (_) {
      // Eski libmpv yapılarında `af` desteklenmeyebilir; en azından
      // seviye_normalizasyonu ve gain 100 uygulanır.
      try {
        await _setMpvProperty('af', '');
        await _setMpvProperty('audio-replay-gain-mode', 'track');
        await _player.setVolume(100);
      } catch (_) {}
    }
  }

  @override
  Future<void> disableEqualizerEffects() async {}
}
