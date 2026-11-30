import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'artwork_cache.dart';
import 'audio_backend.dart';
import 'download_service.dart';
import 'library.dart';
import 'models.dart';
import 'repair_bot.dart';
import 'settings_service.dart';
import 'youtube_service.dart';

/// Tekrar modu. Tercih olarak saklanır ve `playbackState.repeatMode`
/// üzerinden MediaSession/Android Auto'ya da yayınlanır.
enum RepeatMode { off, all, one }

/// İlerleme: konum veya tampon büyümesi. PLAYING tek başına yeterli değil;
/// duraklı akışta `playing` raporlanabilir. Canlı/radyo (süre bilinmiyor/0)
/// akışlarda konum 0'da kalabildiği için 0→0 ilerleme sayılır; on-demand
/// parçada 0'da takılma gerçek stall'dır.
bool playbackHasProgressed({
  required Duration position,
  required Duration buffered,
  required bool playing,
  required Duration? lastPosition,
  required Duration? lastBuffered,
  Duration? duration,
}) {
  if (lastPosition == null || lastBuffered == null) return true;
  if (position > lastPosition) return true;
  if (buffered > lastBuffered + const Duration(milliseconds: 500)) return true;
  final knownOnDemand = duration != null && duration > Duration.zero;
  if (playing && position == Duration.zero && lastPosition == Duration.zero) {
    return !knownOnDemand;
  }
  return false;
}

/// Aynı parçada ilerleme yoksa kullanıcıyı hata ekranında bırakmayız: kısa
/// native play denemesi ardından kuyrukta sonraki çalınabilir parçaya geçilir.
bool shouldRetryStalledPlayback({
  required String trackId,
  required String? lastTrackId,
  required int attempts,
  required int maxRetries,
}) {
  if (lastTrackId != trackId) return true;
  return attempts < maxRetries;
}

/// ExoPlayer'ın bayat/imzalanmamış googlevideo URI'sinde döndürdüğü hatalar.
/// Bu durumda URI önbelleği ve hazır tampon birlikte düşürülmelidir.
bool isStaleUriError(Object error) {
  final text = error.toString().toLowerCase();
  return text.contains('403') ||
      text.contains('source error') ||
      text.contains('response code');
}

/// Merkezi çalar. Bildirim, kilit ekranı, Bluetooth ve Android Auto
/// `audio_service` üzerinden bu sınıfa bağlanır.
///
/// Kuyruk yönetimi, geçiş kimliği (race guard), çevrimdışı öncelik,
/// önbellek/ısıtma, hata kurtarma ve parça atlama mantığı.
class PlayerController extends BaseAudioHandler with ChangeNotifier {
  static final PlayerController instance = PlayerController._();

  Future<void> initAudioSession() async {
    try {
      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration.music());
    } catch (_) {}
  }

  PlayerController._() {
    // Linux'ta just_audio'nun native implementasyonu yok: MissingPluginException
    // -> "parça oynatılamadı". Platforma göre doğru motor seçilir.
    _player = createAudioBackend();
    _player.statusStream.listen(_onPlayerState);
    _player.errorStream.listen((error) => unawaited(_onPlaybackError(error)));
    _player.positionStream.listen((position) {
      _onPosition(position);
      // Kaynak geçişinde eski motorun konumu yayılmaz; arayüz ve medya
      // oturumu yeni parçayı 0. saniyede gösterir.
      if (!_forcePositionZero) {
        debugPrint('CTPOS add position=$position forceZero=$_forcePositionZero');
        _positionCtrl.add(position);
      }
    });
    _player.durationStream.listen((_) => _broadcast());
    // Beğeni mini player, parça listesi veya bildirimden değişebilir. Bildirim
    // ikonu her zaman gerçek Library durumunu yansıtmalı.
    Library.instance.addListener(_onLibraryChanged);

    Connectivity().onConnectivityChanged.listen((results) {
      final online = results.any((r) => r != ConnectivityResult.none);
      if (online && _recovering && current != null) {
        unawaited(_playAt(_index, resumeAt: _player.position, retry: true));
      }
    });

    unawaited(_restorePreferences());
  }

  late final AudioBackend _player;

  /// Eski motorun konumunu yeni parçaya taşımayan UI akışı.
  final StreamController<Duration> _positionCtrl =
      StreamController<Duration>.broadcast();
  /// Medya oturumu için indirilmiş kapak URI'leri (parça ID -> yerel dosya).
  final Map<String, Uri> _localArtwork = <String, Uri>{};

  List<Track> _queue = const <Track>[];
  List<Track> _originalQueue = const <Track>[];
  bool _shuffleMode = false;
  bool _radioMode = true;
  RepeatMode _repeatMode = RepeatMode.off;
  bool _shuffleEnabled = false;
  String _quality = 'veryhigh';

  SharedPreferences? _prefs;
  Future<void>? _prefsFuture;
  bool _prefsReady = false;

  int _index = -1;
  int _transitionId = 0;
  int _activeTransition = 0;
  int _generation = 0;

  bool _loading = false;
  bool _opening = false;
  bool _advancing = false;
  // Hızlı next/prev dokunuşları tek hedefte birleştirilir. Ara parçalar için
  // ağ çözümü/ExoPlayer açılışı beklenmez; yalnızca son hedef çalınır.
  Timer? _advanceCommitTimer;
  int _advanceSteps = 0;
  int? _advanceBaseIndex;
  bool _advanceSeekAbsorbed = false;
  bool _advanceSeekOnly = false;
  // Önizleme eski motoru zaten susturduysa kaynak açılışında ikinci stop
  // yeni AudioTrack'in açılmasını geciktiriyordu.
  bool _advancePreviewSilenced = false;
  bool _advancePreviewWasPlaying = false;
  // Önizleme anında bildirim/kapsülü "buffering" gösterir; await stoppediği
  // için tuş tepkisi gecikmez ve kullanıcı kendini kilitli sanmaz.
  bool _advancePreviewing = false;
  // Kaynak değişip yeni motor ilk konumunu üretinceye kadar eski saniyeyi
  // gizler. next/prev, otomatik geçiş ve doğrudan seçim aynı yolu kullanır.
  bool _forcePositionZero = false;
  bool _recovering = false;
  bool _extending = false;
  bool _shuffleBusy = false;
  Timer? _stallTimer;
  String? _stallTrackId;
  int _stallRetries = 0;
  String? _streamRecoveryTrackId;
  int _streamRecoveryAttempts = 0;
  // YouTube'da bölge/yaş/kaynak kısıtı olan parçalar tekrar tekrar seçilmesin.
  // Kuyrukta bir sonraki çalınabilir parçaya geçmek için kullanılır.
  final Set<String> _unplayableIds = <String>{};
  bool _userPaused = false;
  Duration? _lastActivePosition;
  String? _error;
  String? _errorDetail;
  int _lastBroadcastSecond = -1;
  DateTime _lastRecovery = DateTime.fromMillisecondsSinceEpoch(0);

  Timer? _sleepTimer;
  DateTime? _sleepEndsAt;
  Timer? _inactivityTimer;
  static const Duration _inactivityLimit = Duration(minutes: 10);

  /// Kalan uyku süresi; zamanlayıcı kapalıysa null.
  Duration? get sleepRemaining {
    final end = _sleepEndsAt;
    if (end == null) return null;
    final left = end.difference(DateTime.now());
    return left.isNegative ? Duration.zero : left;
  }

  bool get sleepTimerActive => _sleepEndsAt != null;

  // Arka planda 3 parçanın adresini çözmek aktif ses akışının bant genişliğini
  // yiyor ve takılmaya yol açıyordu. Bir parça, iki adım ileri yeterli.
  static const int _lookahead = 2;
  // Wi-Fi'de sonraki, aktif ve önceki parça aynı anda hazırlanır; mobil veride
  // tek hazırlık yapılır. Böylece next/prev ağ turuna bağlı kalmaz.
  static const int _maxPreloads = 2;

  /// Kurtarma denemeleri kullanıcıyı hata ekranında bekletmemesi için sınırlı.
  /// İlk çözüm tüm yolları yarıştırır; tekrar denemeleri uzun sürmez.
  static const Duration _recoveryResolveTimeout = Duration(seconds: 7);

  static int preloadWorkers({required bool mobileData}) =>
      mobileData ? 1 : _maxPreloads;

  /// Wi-Fi/mobil profilinde arka planda tamponlanacak görünür kart sayısı.
  static int visiblePrepareLimit({required bool mobileData}) =>
      mobileData ? 3 : 5;

  /// İleri yönlü hazırlık derinliği. Prev ve aktif parçanın yedeği her
  /// profilde hazır tutulur; mobil veride ek ileri tampon sınırlandırılır.
  static int preloadLookahead({required bool mobileData}) =>
      mobileData ? 1 : _lookahead;

  /// Tüm kurtarma yolları tükenen parçadan sonra kuyrukta çalınabilir bir
  /// sonraki parça seçer. Başa sarar, daha önce başarısız olanları atlar;
  /// hepsi başarısızsa null döner ve kullanıcıya hata gösterilir.
  static int? recoverySkipIndex({
    required int currentIndex,
    required List<String> ids,
    required Set<String> failedIds,
  }) {
    if (ids.length < 2 || currentIndex < 0 || currentIndex >= ids.length) {
      return null;
    }
    for (var step = 1; step < ids.length; step++) {
      final index = (currentIndex + step) % ids.length;
      final id = ids[index];
      if (id.isEmpty || id == ids[currentIndex] || failedIds.contains(id)) {
        continue;
      }
      return index;
    }
    return null;
  }

  final Set<String> _preloaded = <String>{};
  int _activePreloads = 0;
  // Her feed bölümü ayrıca prepareVisible() çağırıyor; tek kuyruk olmadan
  // onlarca ExoPlayer aynı anda açılıp birbirinin tamponunu bozuyordu.
  Future<void> _visiblePrepareQueue = Future<void>.value();

  /// Otomatik parça geçişindeki kısa nefes. Adres önbellekteyse 1 sn boşluk
  /// gereksizdi; radyo önerisi artık geçişi bloklamadığı için 300 ms yeterli.
  static const Duration transitionDelay = Duration(milliseconds: 300);

  /// Radyo önerisi + sanatçı fallback toplamda 10 saniyeden fazla sürmez.
  static const Duration _radioTimeout = Duration(seconds: 10);
  static const int _maxQueueLength = 50;

  /// Yavaş ağlarda adres çözümü/akış açılışı için önceki 5/9 sn limitleri
  /// "bazı parçalar hiç açılmıyordu" şikayetine yol açıyordu.
  static const Duration _resolveTimeout = Duration(seconds: 30);
  static const Duration _openTimeout = Duration(seconds: 20);
  // Motor "ready" sinyali göndermeden de play() çoğu zaman çalışır. 5 sn
  // beklemek her parçada gereksiz gecikmeydi; kısa süre sonra play() yine
  // denenir (bkz. _ensurePlaying).
  // Dokunma→ses gecikmesi: motor "ready" sinyalini beklemeden play() çağrılır.
  // Yalnızca geri dönüş/timeout için kısa bir üst sınır tutulur.
  static const Duration _readyTimeout = Duration(milliseconds: 250);

  // 3.0.65 stall watchdog'u: sessiz PLAYING durumunda native play komutunu
  // yeniden gönderir, ilerleme yoksa parçayı bir kez baştan açar. Mobil veride
  // ek ağ turu yok; yalnızca yerel motor komutu ve tek retry.
  static const Duration _stallPoll = Duration(milliseconds: 800);
  static const Duration _stallForceAfter = Duration(milliseconds: 1500);
  static const Duration _stallRecoverAfter = Duration(milliseconds: 4000);
  static const Duration _liveForceAfter = Duration(seconds: 10);
  static const Duration _liveRecoverAfter = Duration(seconds: 25);
  static const int _maxStallRetries = 0;

  List<Track> get tracks => _queue;
  int get index => _index;
  bool get loading => _loading;
  String? get error => _error;

  /// Kullanıcıya gösterilmeye hazır hata metni. [error] kod olarak kalır;
  /// arayüz bu metni doğrudan gösterebilir.
  String? get errorMessage {
    final base = switch (_error) {
      'blocked' => 'YouTube bu parçayı engelliyor. Farklı bir parça deneyin.',
      'offline' => 'Bağlantı yok. Parça indirilmediyse çevrimdışı açılamaz.',
      'stream' => 'Ses akışına ulaşılamadı. Tekrar deneyin.',
      _ => null,
    };
    if (base == null) return null;
    final detail = _errorDetail;
    if (detail == null || detail.isEmpty) return base;
    return '$base\n$detail';
  }

  bool get radioMode => _radioMode;
  bool get shuffleMode => _shuffleMode;
  bool get shuffleModeEnabled => _shuffleMode;

  /// Kalıcı shuffle tercihi. Kuyruk 2 parçadan kısaysa fiili shuffle
  /// uygulanmaz, ancak tercih korunur ve sonraki kuyrukta uygulanır.
  bool get shuffleEnabled => _shuffleEnabled;
  RepeatMode get repeatMode => _repeatMode;

  /// Aktif ses kalitesi (`low`/`medium`/`high`/`veryhigh`).
  String get quality => _quality;

  Track? get current =>
      (_index >= 0 && _index < _queue.length) ? _queue[_index] : null;
  // Bildirim/kapsül tuşları kuyruk sonunda da etkin kalır. Radyo açıkken
  // ileri, tekrar tüm liste açıkken her iki yön kuyruğu döndürür.
  bool get hasNext => advanceAvailable(
        index: _index,
        length: _queue.length,
        repeatAll: _repeatMode == RepeatMode.all,
        radioUsable: _radioUsable,
      );
  bool get hasPrevious => retreatAvailable(
        index: _index,
        length: _queue.length,
        repeatAll: _repeatMode == RepeatMode.all,
      );

  Stream<bool> get playingStream => _player.playingStream;
  Stream<Duration> get positionStream => _positionCtrl.stream;
  Stream<Duration?> get durationStream => _player.durationStream;

  bool get playing => _player.playing;
  /// Önizleme sırasında yeni parça henüz açılmamış olsa bile 0 döner; eski
  /// parçanın saniyesi bildirimde/kapsülde görünmez.
  Duration get position => _forcePositionZero ? Duration.zero : _player.position;
  Duration get buffered =>
      _forcePositionZero ? Duration.zero : _player.buffered;

  int _nextTransition() => ++_transitionId;

  bool _isStale(int transition, int generation) =>
      transition != _activeTransition || generation != _generation;

  Future<void> playQueue(
    List<Track> tracks,
    int startIndex, {
    bool radio = true,

    /// Oda senkronu gibi kuyruğun birebir uygulanması gereken durumlarda
    /// kullanıcı shuffle tercihi yerel sırayı karıştırmasın. Tercih korunur;
    /// sonraki elle başlatılan çalmalarda yeniden uygulanır.
    bool useShufflePreference = true,
  }) async {
    if (tracks.isEmpty) return;
    await _restorePreferences();
    final safeIndex = startIndex.clamp(0, tracks.length - 1);
    _queue = List<Track>.unmodifiable(tracks);
    _originalQueue = _queue;
    _unplayableIds.clear();
    _index = safeIndex;
    _shuffleMode = false;
    _radioMode = radio && Library.instance.radioEnabled;
    _applyShuffle(enabled: useShufflePreference && _shuffleEnabled);
    _publishQueue();
    await _playAt(_index);
  }

  /// "Radyo olarak çal" kullanıcı niyeti: tercih kapalıysa da radyo modunu
  /// açar. Aksi halde düğme sessizce hiçbir şey yapmıyordu.
  Future<void> startRadio(List<Track> tracks, int startIndex) async {
    if (tracks.isEmpty) return;
    if (!Library.instance.radioEnabled) {
      await Library.instance.setRadioEnabled(true);
    }
    await playQueue(tracks, startIndex, radio: true);
  }

  Future<void> playAt(
    int index, {
    Duration? resumeAt,
    bool retry = false,
  }) =>
      _playAt(index, resumeAt: resumeAt, retry: retry);

  Future<void> _playAt(
    int index, {
    Duration? resumeAt,
    bool retry = true,
    bool forceFresh = false,
    bool alreadySilenced = false,
    bool fromAdvance = false,
  }) async {
    if (index < 0 || index >= _queue.length) return;
    // Sıfırdan başlayan her kaynak açılışında eski motorun saniyesini gizle.
    // Kurtarma/oda senkronu gibi resumeAt dolu çağrılarda konum korunur.
    final startsFromZero = resumeAt == null || resumeAt.inMilliseconds == 0;
    if (startsFromZero) {
      _forcePositionZero = true;
      _lastActivePosition = null;
      _lastBroadcastSecond = -1;
      _positionCtrl.add(Duration.zero);
    }
    try {
    // Başka bir parça doğrudan seçildiyse bekleyen next/prev grubu artık
    // geçerli değil; eski hedefi çalmaya kalkmasın. Geçiş commit'i önizleme
    // konumunu yeni kaynak açılana kadar korumalı.
    _cancelAdvanceIntentBatch(preservePreview: fromAdvance);

    final transition = _nextTransition();
    _activeTransition = transition;
    final generation = ++_generation;

    _index = index;
    // Kullanıcı bu parçayı elle yeniden seçtiyse bir önceki başarısızlık
    // kaydını sil; taze deneme hakkı verilmiş olur.
    _unplayableIds.remove(_queue[index].id);
    _loading = true;
    _error = null;
    _errorDetail = null;
    _userPaused = false;
    _lastActivePosition = null;
    _resetStallWatch(_queue[index].id);
    final track = _queue[index];
    _publishMediaItem(track);
    _broadcast();
    notifyListeners();
    unawaited(_preloadArtwork(track));
    Object? resolveError;
    Uri? uri;
    try {
      // 403 sonrası track.sourceUrl de bayat olabilir; önbelleği değil
      // doğrudan taze çözümü zorla kullan.
      if (forceFresh) {
        uri = await YoutubeService.instance
            .forceDirect(track.id)
            .timeout(_resolveTimeout);
      } else {
        uri = await _resolveTrack(track);
      }
    } catch (error) {
      resolveError = error;
    }
    if (_isStale(transition, generation)) return;

    if (uri != null) {
      final failure = await _tryOpen(
        uri,
        track: track,
        resumeAt: resumeAt,
        transition: transition,
        generation: generation,
        alreadySilenced: alreadySilenced,
      );
      if (failure == null || _isStale(transition, generation)) return;
      resolveError = failure;
    }

    if (resolveError is AudioBlocked) {
      if (kDebugMode) {
        debugPrint('CT AudioBlocked ${track.id}: ${resolveError.reason}');
      }
      unawaited(RepairBot.instance.reportEvent('audio_blocked', {
        'video_id': track.id,
        'reason': resolveError.reason,
      }));
    } else if (kDebugMode) {
      debugPrint('CT _playAt ${track.id}: $resolveError');
    }

    await _failOrRecover(
      track: track,
      resumeAt: resumeAt,
      retry: retry,
      blocked: resolveError is AudioBlocked,
      transition: transition,
      generation: generation,
      resolveError: resolveError,
    );
    } finally {
      if (startsFromZero) {
        debugPrint('CTPOS finally forceZero=false playerPos=${_player.position}');
        _forcePositionZero = false;
        _positionCtrl.add(_player.position);
      }
    }
  }

  /// Kaynağı açar, hazır olana kadar bekler ve `play()`'i tam bir kez garanti
  /// eder. Hata döner; başarı/stale durumda null döner.
  Future<Object?> _tryOpen(
    Uri uri, {
    required Track track,
    required Duration? resumeAt,
    required int transition,
    required int generation,
    bool alreadySilenced = false,
  }) async {
    _opening = true;
    try {
      // Hazır havuz başlangıç konumu 0 için geçerli; farklı konumda URI
      // anahtarını kullanmaz, normal açılışta seek yapılır.
      final poolKey =
          (resumeAt == null || resumeAt.inMilliseconds == 0) ? track.id : null;
      await _setSource(uri, resumeAt,
          poolKey: poolKey, alreadySilenced: alreadySilenced);
      if (_isStale(transition, generation)) return null;

      _loading = false;
      _error = null;
      _broadcast();
      notifyListeners();

      // openAndPlay() zaten ilk play()'i gönderdi. Motor PLAYING'e geçmediyse
      // kısa hazır beklemesiyle ikinci denemeyi yapar; çift play() maliyeti
      // yalnızca bu nadir yolda oluşur.
      // 3.0.65 hızlı yolu: play() komutu kabul edildiyse motor hazır sinyalini
      // beklemeden devam et. "Henüz PLAYING değil" durumunu hata sayıp ağır
      // kurtarmaya girmek ilk açılışı geciktiriyordu.
      if (!_player.playing) await _ensurePlaying(transition, generation);
      if (_isStale(transition, generation)) return null;
      // Motor PLAYING bildirip konum ilerletmediğinde (sessiz play) watchdog
      // devreye girer; ilerleme varsa timer hiçbir şey yapmadan kapanır.
      _startStallWatch(track.id, transition, generation);
      _unplayableIds.remove(track.id);
      unawaited(Library.instance.remember(track));
      // İlk tamponun bir kısmı gelir gelmez sonraki parçayı ısıt. 4 sn
      // beklemek radyo geçişinde adresin soğuk kalmasına yol açıyordu;
      // eşzamanlı prefetch sayısı _maxPreloads ile sınırlı.
      // Sıradaki parçanın tamponu çalış başlar başlamaz ısınır; next() hiçbir
      // ağ turu/ExoPlayer açılışı beklemeden hazır motoru devralır.
      Timer(const Duration(milliseconds: 150), () {
        if (_isStale(transition, generation)) return;
        unawaited(_preloadUpcoming());
        // Kuyruk sonunda next() dokunması radyo ağ isteğine takılmasın;
        // son üç parçadayken öneriler arka planda genişletilir.
        if (_radioUsable && _index + 1 >= _queue.length - 2) {
          unawaited(_extendRadio());
        }
      });
      return null;
    } catch (error) {
      if (_isStale(transition, generation)) return null;
      return error;
    } finally {
      _opening = false;
    }
  }

  Future<void> _ensurePlaying(int transition, int generation) async {
    if (_isStale(transition, generation)) return;
    // Önce play(): ExoPlayer/AVPlayer açılan kaynağı tamponlarken de play()
    // çağrısını kabul eder. "ready" beklemek 1.5 sn'ye kadar gecikme
    // yaratıyordu; kullanıcı dokunduğunda sesin hemen başlaması için motor
    // hazır sinyalini beklemeden ilk play() yapılır.
    try {
      await _player.play();
      return;
    } catch (_) {
      // Bazı motorlar open() hemen sonrasında play()'i reddeder.
    }
    final status = _player.status;
    if (status != PlaybackStatus.ready && status != PlaybackStatus.buffering) {
      try {
        await _player.statusStream
            .firstWhere(
              (s) =>
                  s == PlaybackStatus.ready ||
                  s == PlaybackStatus.buffering ||
                  s == PlaybackStatus.completed,
              orElse: () => _player.status,
            )
            .timeout(_readyTimeout);
      } catch (_) {
        // Motor hazır sinyali göndermese de ikinci play() denenmelidir.
      }
    }
    if (_isStale(transition, generation)) return;
    try {
      await _player.play();
    } catch (_) {}
  }

  void _stopStallWatch() {
    _stallTimer?.cancel();
    _stallTimer = null;
  }

  void _resetStallWatch(String trackId) {
    _stopStallWatch();
    if (_stallTrackId != trackId) {
      _stallTrackId = trackId;
      _stallRetries = 0;
    }
    if (_streamRecoveryTrackId != trackId) {
      _streamRecoveryTrackId = trackId;
      _streamRecoveryAttempts = 0;
    }
  }

  /// 3.0.65 watchdog'u. `playing` bildirimi gelsen bile konum/tampon
  /// ilerlemiyorsa motor takılmıştır. Önce native pause→play (ek ağ yok),
  /// sonra aynı parça için tek tam retry.
  void _startStallWatch(String trackId, int transition, int generation) {
    _resetStallWatch(trackId);
    var lastPosition = _player.position;
    var lastBuffered = _player.buffered;
    var stalledSince = DateTime.now();
    var liveZeroSince = DateTime.now();
    var forceSent = false;
    final trackIsRadio = trackId.startsWith('radio:');

    _stallTimer = Timer.periodic(_stallPoll, (_) {
      if (_isStale(transition, generation) || current?.id != trackId) {
        _stopStallWatch();
        return;
      }
      final now = DateTime.now();
      final status = _player.status;
      if (_error != null ||
          _loading ||
          _opening ||
          _advancing ||
          _recovering ||
          _userPaused ||
          status == PlaybackStatus.completed ||
          status == PlaybackStatus.idle) {
        stalledSince = now;
        liveZeroSince = now;
        lastPosition = _player.position;
        lastBuffered = _player.buffered;
        forceSent = false;
        return;
      }

      final position = _player.position;
      final buffered = _player.buffered;
      final duration = _player.duration;
      final progressed = playbackHasProgressed(
        position: position,
        buffered: buffered,
        playing: _player.playing,
        lastPosition: lastPosition,
        lastBuffered: lastBuffered,
        duration: duration,
      );
      final liveLike =
          trackIsRadio || duration == null || duration == Duration.zero;
      final liveZeroStuck = _player.playing &&
          position == Duration.zero &&
          lastPosition == Duration.zero &&
          buffered <= lastBuffered + const Duration(milliseconds: 500) &&
          liveLike;
      lastPosition = position;
      lastBuffered = buffered;

      if (progressed || liveZeroStuck) {
        stalledSince = now;
        if (liveZeroStuck) {
          // Canlı akışta konum 0'da kalabilir; yalnızca uzun süre tampon da
          // büyümezse motoru yeniden tetikle.
          if (!forceSent && now.difference(liveZeroSince) >= _liveForceAfter) {
            forceSent = true;
            unawaited(_forceNativePlay(trackId));
          }
          if (now.difference(liveZeroSince) >= _liveRecoverAfter) {
            _stopStallWatch();
            unawaited(_handleStalledPlayback(
              trackId,
              transition: transition,
              generation: generation,
            ));
          }
        } else {
          liveZeroSince = now;
          forceSent = false;
        }
        return;
      }
      liveZeroSince = now;
      final forceDelay = liveLike ? _liveForceAfter : _stallForceAfter;
      final recoverDelay = liveLike ? _liveRecoverAfter : _stallRecoverAfter;
      if (!forceSent && now.difference(stalledSince) >= forceDelay) {
        forceSent = true;
        unawaited(_forceNativePlay(trackId));
        return;
      }
      if (now.difference(stalledSince) >= recoverDelay) {
        _stopStallWatch();
        unawaited(_handleStalledPlayback(
          trackId,
          transition: transition,
          generation: generation,
        ));
      }
    });
  }

  /// just_audio `playing` true iken play() no-op olabiliyor. Kısa pause
  /// bayrağı temizler, ikinci play() gerçek native komutu gönderir.
  Future<void> _forceNativePlay(String trackId) async {
    if (_userPaused || current?.id != trackId) return;
    try {
      await _player.pause().timeout(const Duration(milliseconds: 150));
    } catch (_) {}
    if (_userPaused || current?.id != trackId) return;
    try {
      await _player.play().timeout(const Duration(milliseconds: 300));
    } catch (_) {}
    if (kDebugMode) debugPrint('CT stall: native play forced for $trackId');
    unawaited(RepairBot.instance.reportEvent('playback_stall_force_play', {
      'video_id': trackId,
    }));
  }

  Future<void> _handleStalledPlayback(
    String trackId, {
    required int transition,
    required int generation,
  }) async {
    if (_isStale(transition, generation) || _userPaused) return;
    final track = current;
    if (track == null || track.id != trackId) return;
    _stopStallWatch();

    if (shouldRetryStalledPlayback(
      trackId: trackId,
      lastTrackId: _stallTrackId,
      attempts: _stallRetries,
      maxRetries: _maxStallRetries,
    )) {
      _stallTrackId = trackId;
      _stallRetries++;
      final resumeAt = _lastActivePosition ?? _player.position;
      unawaited(RepairBot.instance.reportEvent('playback_stall_retry', {
        'video_id': trackId,
        'attempt': _stallRetries,
      }));
      await _playAt(_index, resumeAt: resumeAt, retry: true);
      return;
    }

    // Bayat/boş tamponlu kaynakta bekleme: kuyrukta başka parça varsa ona
    // geç. Aksi halde kullanıcıyı hata ekranında kilitli bırakmayız.
    final skipped = await _skipUnplayable(
      track: track,
      blocked: false,
      resolveError: 'stall playback',
      transition: transition,
      generation: generation,
    );
    if (skipped) return;

    _loading = false;
    _error = 'stream';
    unawaited(RepairBot.instance.reportEvent('playback_stall_failed', {
      'video_id': trackId,
      'attempts': _stallRetries,
    }));
    _broadcast();
    notifyListeners();
  }

  /// Çözülemeyen parçayı kuyrukta atlar. Başarılıysa yeni parçanın akışı
  /// başlatılmış olur; çağıran hemen dönmelidir.
  Future<bool> _skipUnplayable({
    required Track track,
    required bool blocked,
    required Object? resolveError,
    required int transition,
    required int generation,
  }) async {
    if (_isStale(transition, generation)) return false;
    var offline = false;
    try {
      final connections = await Connectivity().checkConnectivity();
      offline = connections.every((r) => r == ConnectivityResult.none);
    } catch (_) {}
    if (offline) return false;

    final skipTo = recoverySkipIndex(
      currentIndex: _index,
      ids: _queue.map((t) => t.id).toList(growable: false),
      failedIds: _unplayableIds,
    );
    if (skipTo == null) return false;
    _unplayableIds.add(track.id);
    unawaited(RepairBot.instance.reportEvent('playback_unavailable_skip', {
      'video_id': track.id,
      'next_video_id': _queue[skipTo].id,
      'blocked': blocked,
      'error': resolveError?.toString(),
    }));
    _loading = true;
    _error = null;
    _errorDetail = null;
    _broadcast();
    notifyListeners();
    await _playAt(skipTo, retry: true);
    return true;
  }

  /// AudioBlocked/stream hatasında: bir kez forceDirect, sonra alternatif
  /// kaynak, sonra kullanıcıya anlaşılır hata.
  Future<void> _failOrRecover({
    required Track track,
    required Duration? resumeAt,
    required bool retry,
    required bool blocked,
    required int transition,
    required int generation,
    Object? resolveError,
  }) async {
    // Tüm istemciler "unplayable/login required" döndüyse tekrar çözüm denemesi
    // aynı sonucu verir; kuyrukta başka parça varsa hemen ona geç.
    if (blocked &&
        await _skipUnplayable(
          track: track,
          blocked: blocked,
          resolveError: resolveError,
          transition: transition,
          generation: generation,
        )) {
      return;
    }
    if (retry) {
      _loading = true;
      _error = null;
      _broadcast();
      notifyListeners();
      Uri? direct;
      try {
        direct = await YoutubeService.instance
            .forceDirect(track.id)
            .timeout(_recoveryResolveTimeout);
      } catch (_) {}
      if (_isStale(transition, generation)) return;
      if (direct != null) {
        final failure = await _tryOpen(
          direct,
          track: track,
          resumeAt: resumeAt,
          transition: transition,
          generation: generation,
        );
        if (failure == null || _isStale(transition, generation)) return;
      }

      // Alternatif kaynak: cache tamamen temizlenip servisin Invidious
      // dahil tüm çözüm yolları sıfırdan denenir.
      YoutubeService.instance.clearCache();
      Uri? alternative;
      try {
        alternative = await YoutubeService.instance
            .audioUri(track.id, priority: true)
            .timeout(_recoveryResolveTimeout);
      } catch (_) {}
      if (_isStale(transition, generation)) return;
      if (alternative != null) {
        final failure = await _tryOpen(
          alternative,
          track: track,
          resumeAt: resumeAt,
          transition: transition,
          generation: generation,
        );
        if (failure == null || _isStale(transition, generation)) return;
      }
    }

    if (_isStale(transition, generation)) return;
    final errText = resolveError?.toString() ?? '';
    if (errText.contains('Cannot initialize effect engine') ||
        errText.contains('AudioEffect')) {
      try {
        await _player.disableEqualizerEffects();
      } catch (_) {}
      try {
        await SettingsService.instance.setEqualizerEnabled(false);
      } catch (_) {}
      Uri? retryUri;
      try {
        retryUri = await _resolveTrack(track).timeout(_recoveryResolveTimeout);
      } catch (_) {}
      if (!_isStale(transition, generation) && retryUri != null) {
        final failure = await _tryOpen(
          retryUri,
          track: track,
          resumeAt: resumeAt,
          transition: transition,
          generation: generation,
        );
        if (failure == null || _isStale(transition, generation)) return;
        resolveError = failure;
      }
    }
    var code = blocked ? 'blocked' : 'stream';
    try {
      final connections = await Connectivity().checkConnectivity();
      if (connections.every((r) => r == ConnectivityResult.none)) {
        code = 'offline';
      }
    } catch (_) {}

    // Tüm kurtarma yolları tükendiyse kısıtlı parçada kalmayıp sonraki
    // çalınabilir parçaya geç.
    if (await _skipUnplayable(
      track: track,
      blocked: blocked,
      resolveError: resolveError,
      transition: transition,
      generation: generation,
    )) {
      return;
    }

    _loading = false;
    _error = code;
    _errorDetail = resolveError?.toString();
    unawaited(RepairBot.instance.reportEvent('playback_alternative_failed', {
      'video_id': track.id,
      'blocked': blocked,
      'code': code,
      'radio_skip': false,
      'error': resolveError?.toString(),
    }));
    _broadcast();
    notifyListeners();
    // Cold-start/temporary resolve failures: one delayed retry for same track.
    if (retry && code != 'offline' && !_isStale(transition, generation)) {
      final idx = _index;
      Future<void>.delayed(const Duration(seconds: 2), () async {
        if (_isStale(transition, generation)) return;
        if (current?.id != track.id || _index != idx) return;
        if (_player.playing) return;
        await _playAt(idx, resumeAt: resumeAt, retry: false, forceFresh: true);
      });
    }
  }

  Future<Uri> _resolveTrack(
    Track track, {
    bool priority = true,
  }) async {
    final saved = DownloadService.instance.savedPathOf(track.id);
    if (saved != null && File(saved).existsSync()) return Uri.file(saved);
    final direct = track.sourceUrl;
    if (direct != null && direct.isNotEmpty) return Uri.parse(direct);
    // Prefetch zaten sürüyorsa aynı çözümü bekler; ikinci ağ isteği açılmaz.
    // priority yalnızca kullanıcı dokunuşunda semaphore'u atlar. Arka plan
    // ısıtması sıraya girmez; aksi halde 10 kart aynı anda InnerTube'a
    // saldırıp ilk parçanın tamponunu geciktiriyordu.
    final resolving = YoutubeService.instance.uriFor(track.id, priority: priority);
    try {
      return await resolving.timeout(_resolveTimeout);
    } on TimeoutException {
      // Timeout çağırana döner ama arka plandaki future map'de kalmasın;
      // sonraki dokunuş aynı bayat çözüme bağlanmasın.
      YoutubeService.instance.dropResolve(track.id, resolving);
      rethrow;
    }
  }

  Map<String, String> _headersFor(Uri uri) {
    final isYoutube = uri.host.endsWith('googlevideo.com') ||
        uri.host.endsWith('youtube.com');
    // Tarayıcı header'ları yalnızca YouTube hostlarına gönderilir. Doğrudan
    // MP3/CDN adreslerinde bazı sunucular bu header'larla 406/boş yanıt veriyordu.
    final headers = <String, String>{'Accept': '*/*'};
    if (isYoutube) {
      headers.addAll(<String, String>{
        'User-Agent': 'Mozilla/5.0 (Linux; Android 14) '
            'AppleWebKit/537.36 (KHTML, like Gecko) '
            'Chrome/126.0 Mobile Safari/537.36',
        'Accept-Encoding': 'identity;q=1, *;q=0',
        'Referer': 'https://www.youtube.com/',
        'Origin': 'https://www.youtube.com/',
      });
    }
    return headers;
  }

  Future<void> _setSource(
    Uri uri,
    Duration? resumeAt, {
    String? poolKey,
    bool alreadySilenced = false,
  }) async {
    final headers = _headersFor(uri);
    // Normal dokunuşta havuzdan devralma öncesi eski motoru susturur. Next/prev
    // önizlemesi bunu zaten yaptıysa ikinci stop yeni kaynağın açılışını
    // geciktirir/susturur; o yüzden tekrar gönderilmez.
    if (!alreadySilenced) await _player.stopActive();
    // Görünen kartlar arka planda tamponlandıysa dokunmada yalnızca play()
    // kalır; yeni akışın ilk paketini beklemek 2-3 saniye sürüyordu.
    final prepared = await _player.openAndPlayIfPrepared(
      uri,
      headers: headers,
      initialPosition: resumeAt,
      tag: mediaItem.value,
      poolKey: poolKey,
    );
    if (poolKey != null) {
      // Havuzdaki motor active motora devredildi (ya da bayattı). Artık o ID
      // hazır sayılmaz; sonraki next/prev için yeniden tamponlanabilir.
      _preloaded.remove(poolKey);
    }
    if (prepared) {
      return;
    }
    // Lazy preparation + play() aynı motor çağrısında: ExoPlayer/AVPlayer
    // tamponu beklerken medya oturumu zaten PLAYING durumuna geçer.
    await _player
        .openAndPlay(
          uri,
          headers: headers,
          initialPosition: resumeAt,
          tag: mediaItem.value,
        )
        .timeout(_openTimeout);
  }

  /// Ana sayfa/arama sonuçlarındaki ilk satırları ses motorunda ısıtır.
  /// Yalnızca ilk birkaç parça: her hazırlık ek veri ve bellek kullanır.
  Future<void> prepareVisible(List<Track> tracks) {
    final job = _visiblePrepareQueue.then((_) => _prepareVisible(tracks));
    _visiblePrepareQueue = job.catchError((Object _) {});
    return job;
  }

  Future<void> _prepareVisible(List<Track> tracks) async {
    if (tracks.isEmpty) return;
    await _restorePreferences();
    // Paralel ExoPlayer açılışları InnerTube/403 ve boş tampon üretiyordu.
    // İlk kartlar sırayla ısıtılır; ilk parça ~1 sn, sonraki birkaç saniye
    // içinde hazır olur. Wi-Fi'de 5, mobil veride 3 kart yeterli.
    final mobile = YoutubeService.instance.mobileData;
    final limit = visiblePrepareLimit(mobileData: mobile);
    // Sırayla açmak 4. kartı 10 saniyeden geçe hazırlıyordu. Küçük ve sabit
    // bir paralellik (Wi-Fi 3, mobil 2) ilk ekranı 1 sn içinde çalınabilir
    // tutar; adres çözümü yine tek semaphore'dan geçer.
    final workers = mobile ? 2 : 3;
    var next = 0;
    var started = 0;
    Future<void> worker() async {
      while (true) {
        if (started >= limit || next >= tracks.length) return;
        final track = tracks[next++];
        if (track.id.isEmpty || track.id == current?.id) continue;
        started++;
        try {
          final uri = await _resolveTrack(track, priority: false);
          var ok = await _player.prepare(
            uri,
            headers: _headersFor(uri),
            poolKey: track.id,
          );
          if (!ok) {
            YoutubeService.instance.dropUri(track.id);
            // Arka plan ısıtması kullanıcı dokunuşuyla aynı öncelik hattına
            // girmesin; aksi halde görünmeyen kartlar gerçek dokunuşu geciktirir.
            final fresh = await _resolveTrack(track, priority: false);
            ok = await _player.prepare(
              fresh,
              headers: _headersFor(fresh),
              poolKey: track.id,
            );
          }
        } catch (_) {}
      }
    }

    await Future.wait(List.generate(workers, (_) => worker()));
  }

  void _onPosition(Duration position) {
    // Eski motorun konumu yeni parçaya taşınmasın: kaynak değişene kadar
    // ne "son konum" olarak saklanır ne de medya oturumuna yayılır.
    if (_forcePositionZero) return;
    if (_player.playing && position > Duration.zero) {
      _lastActivePosition = position;
    }
    // Bildirim/media session 1 sn'de bir güncellenince bazı cihazlarda ses
    // yolunda mikro kesintiler oluyordu. Arayüz kendi positionStream'ini
    // kullandığı için 3 sn'lik kova yeterli.
    final bucket = position.inSeconds ~/ 3;
    if (bucket == _lastBroadcastSecond) return;
    _lastBroadcastSecond = bucket;
    _broadcast();
  }

  /// Zaten çalıyorsa dokunmaz, duraklatılmışsa devam ettirir. Sesli arama
  /// sonrası ve medya `play` komutu bu yolu kullanır.
  Future<void> resume() async {
    if (_error != null && current != null) {
      await retry();
      return;
    }
    if (_player.playing) {
      _userPaused = false;
      return;
    }
    _userPaused = false;
    if (_player.volume == 0) await _player.setVolume(1);
    await _player.play();
    if (_stallTimer == null && !_loading && !_opening && current != null) {
      _startStallWatch(current!.id, _activeTransition, _generation);
    }
    _broadcast();
  }

  /// Ayarlar ekranından ekolayzer açılıp/kapatıldığında veya başlangıçta bir
  /// kez çağrılır. Parça başına çağrılmaz; aksi halde ses kırılır.
  Future<void> refreshEqualizer() => _applyEqualizer();

  Future<void> _applyEqualizer() async {
    if (kIsWeb || !(Platform.isAndroid || Platform.isLinux)) return;
    final settings = SettingsService.instance;
    if (!settings.ready) return;
    try {
      await _player.applyEqualizer(
        settings.equalizerEnabled,
        settings.equalizerPreset,
      );
    } catch (e) {
      if (kDebugMode) debugPrint('CT equalizer: $e');
      try {
        await _player.disableEqualizerEffects();
      } catch (_) {}
      try {
        await SettingsService.instance.setEqualizerEnabled(false);
      } catch (_) {}
    }
  }

  void _onPlayerState(PlaybackStatus status) {
    _broadcast();
    if (status == PlaybackStatus.completed && !_opening && !_loading) {
      unawaited(_advance(auto: true));
      return;
    }
    // Safety net: some backends emit idle on source error without errorStream.
    if (status == PlaybackStatus.idle &&
        !_opening &&
        !_loading &&
        !_recovering &&
        !_userPaused &&
        _error == null &&
        current != null &&
        !_player.playing) {
      final now = DateTime.now();
      if (now.difference(_lastRecovery) >= const Duration(seconds: 4)) {
        _lastRecovery = now;
        _recovering = true;
        final track = current!;
        unawaited(() async {
          try {
            YoutubeService.instance.dropUri(track.id);
            await _playAt(_index, resumeAt: _player.position, retry: true);
          } finally {
            _recovering = false;
          }
        }());
      }
    }
  }

  Future<void> _advance({bool auto = false}) async {
    if (_advancing || _shuffleBusy) return;
    _advancing = true;
    try {
      final generation = _generation;
      // Döngü/tek parça modu radyo ile çakışmaz.
      final canExtendRadio = _radioUsable && _repeatMode == RepeatMode.off;

      if (auto) {
        if (_repeatMode == RepeatMode.one) {
          await Future<void>.delayed(transitionDelay);
          if (_generation != generation) return;
          await _playAt(_index, resumeAt: Duration.zero);
          return;
        }

        final nextIndex = _index + 1;
        final hasQueuedNext = nextIndex < _queue.length;
        // Radyo önerisi bir ağ isteği; son iki parça kala kuyruğu genişletirken
        // sonraki parçayı bekletme. Yalnızca kuyruk bitmişse beklemek gerekir.
        if (canExtendRadio && hasQueuedNext && nextIndex >= _queue.length - 2) {
          unawaited(_extendRadio());
        }
        if (hasQueuedNext && (_queue[nextIndex].sourceUrl ?? '').isEmpty) {
          unawaited(YoutubeService.instance.prefetch(_queue[nextIndex].id));
        }
        await Future<void>.delayed(transitionDelay);
        if (_generation != generation) return;
        if (!hasQueuedNext && canExtendRadio) await _extendRadio();
      }

      if (hasNext) {
        await _playAt(_index + 1);
        return;
      }

      // Kuyruk sonu.
      if (_repeatMode == RepeatMode.all && _queue.isNotEmpty) {
        await _playAt(0, resumeAt: Duration.zero);
        return;
      }
      if (_repeatMode == RepeatMode.one && _queue.isNotEmpty) {
        await _playAt(_index, resumeAt: Duration.zero);
        return;
      }

      // Manuel next() kuyruk sonundaysa radyoyu genişletir ama 10 sn'lik
      // ağ işini dokunmaya bağlamaz; kısa bir süre bekleyip devam eder.
      if (canExtendRadio) {
        await _extendRadio().timeout(
          const Duration(seconds: 3),
          onTimeout: () {},
        );
        if (auto && _generation != generation) return;
        if (hasNext) {
          await _playAt(_index + 1);
          return;
        }
      }

      // repeat off + radyo kapalı: otomatik geçişte dur.
      if (auto && _queue.isNotEmpty) {
        _userPaused = true;
        _stopStallWatch();
        await _player.pause();
        await _player.seek(Duration.zero);
        _broadcast();
      }
    } finally {
      _advancing = false;
    }
  }

  Future<void> _extendRadio() async {
    final seed = current;
    if (seed == null || _extending || !_radioUsable) return;
    _extending = true;
    final deadline = DateTime.now().add(_radioTimeout);
    Duration remaining() {
      final left = deadline.difference(DateTime.now());
      return left.isNegative ? Duration.zero : left;
    }

    try {
      List<Track> more = const <Track>[];
      try {
        more = await YoutubeService.instance
            .related(seed.id, limit: 30)
            .timeout(remaining());
      } catch (_) {}

      // related boşsa/en çok 10 sn içinde topArtist tohumuyla devam et.
      if (more.isEmpty) {
        final top = Library.instance.topArtist;
        final name = (top != null && top.trim().isNotEmpty)
            ? top
            : (seed.artist.trim().isNotEmpty && seed.artist != 'Bilinmeyen'
                ? seed.artist
                : null);
        final left = remaining();
        if (name != null && left > Duration.zero) {
          try {
            more = await YoutubeService.instance
                .artistTracks(name, channelId: seed.artistId, limit: 30)
                .timeout(left);
          } catch (_) {}
        }
      }
      if (more.isEmpty) return;

      final existing = _originalQueue.map((track) => track.id).toSet();
      final fresh = <Track>[];
      for (final track in more) {
        if (track.id.isEmpty || track.id == seed.id) continue;
        if (!existing.add(track.id)) continue;
        fresh.add(track);
        if (_originalQueue.length + fresh.length >= _maxQueueLength) break;
      }
      if (fresh.isEmpty) return;

      final original = [..._originalQueue, ...fresh];
      if (_shuffleMode) {
        _queue = List<Track>.unmodifiable([
          ..._queue,
          ...fresh.toList()..shuffle(),
        ]);
      } else {
        _queue = List<Track>.unmodifiable(original);
      }
      _originalQueue = List<Track>.unmodifiable(original);
      _publishQueue();
      notifyListeners();
    } finally {
      _extending = false;
    }
  }

  Future<void> extendRadio() => _extendRadio();

  /// Kitaplıktan yerel çalma sırasına parça ekler (oda dışı kullanım).
  Future<void> addToQueue(Track track) async {
    if (track.id.isEmpty || _queue.length >= _maxQueueLength) return;
    if (_queue.any((item) => item.id == track.id)) return;
    final next = List<Track>.from(_queue)..add(track);
    _queue = List<Track>.unmodifiable(next);
    _originalQueue = List<Track>.unmodifiable([..._originalQueue, track]);
    _publishQueue();
    notifyListeners();
  }

  Future<void> _onPlaybackError(Object error) async {
    if (kDebugMode) debugPrint('CT playback error: $error');
    // Android efekt motoru hatası ve iptal edilen eski yükleme oynatma
    // hatası değildir. Bunları kurtarmak aynı parçayı yeniden açıp sesleri
    // üst üste bindiriyor.
    if (isAudioEffectError(error) || isBenignPlaybackError(error)) return;
    final track = current;
    if (_recovering || track == null) return;

    // İmzalı googlevideo adresi bayatlaşınca ExoPlayer 403 döndürür. Bu
    // durumda yalnızca URI'yi değil hazır tamponu da düşürmek gerekir; aksi
    // halde bir sonraki dokunuş aynı ölü adresi kullanır.
    final uriError = isStaleUriError(error);
    if (!uriError && (_loading || _error != null)) return;

    final now = DateTime.now();
    if (now.difference(_lastRecovery) <
        (uriError
            ? const Duration(seconds: 1)
            : const Duration(seconds: 4))) {
      return;
    }
    if (uriError) {
      if (_streamRecoveryTrackId != track.id) {
        _streamRecoveryTrackId = track.id;
        _streamRecoveryAttempts = 0;
      }
      // Aynı parçada en fazla iki taze çözüm denemesi; sonsuz döngü yok.
      if (_streamRecoveryAttempts >= 2) return;
      _streamRecoveryAttempts++;
    }

    _lastRecovery = now;
    _recovering = true;
    try {
      YoutubeService.instance.clearCache();
      _player.dropPrepared(track.id);
      _preloaded.remove(track.id);
      await _playAt(
        _index,
        resumeAt: _player.position,
        retry: true,
        forceFresh: true,
      );
    } finally {
      _recovering = false;
      _broadcast();
    }
  }

  Future<void> retry({bool userInitiated = true}) {
    if (userInitiated) {
      RepairBot.instance.notifyPlaybackUserAction();
      _stallRetries = 0;
      _stallTrackId = current?.id;
      _streamRecoveryAttempts = 0;
      _streamRecoveryTrackId = current?.id;
    }
    return _playAt(_index, retry: true);
  }

  /// [minutes] 0 veya daha küçükse zamanlayıcı iptal edilir.
  Future<void> setSleepTimer(int minutes) async {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepEndsAt = null;
    if (minutes > 0) {
      _sleepEndsAt = DateTime.now().add(Duration(minutes: minutes));
      _sleepTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        final left = sleepRemaining;
        if (left == null || left > Duration.zero) {
          notifyListeners();
          return;
        }
        cancelSleepTimer();
        _stopStallWatch();
        _userPaused = true;
        if (_player.playing) unawaited(_player.pause());
      });
    }
    notifyListeners();
  }

  void cancelSleepTimer() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepEndsAt = null;
    notifyListeners();
  }

  Future<void> toggle() async {
    if (_error != null && current != null) {
      await retry();
      return;
    }
    if (_player.playing) {
      _userPaused = true;
      _stopStallWatch();
      await _player.pause();
    } else {
      _userPaused = false;
      // Bir önceki fade-in yarıda kesilmişse ses 0'da kalmış olabilir.
      if (_player.volume == 0) await _player.setVolume(1);
      await _player.play();
      if (_stallTimer == null && !_loading && !_opening && current != null) {
        _startStallWatch(current!.id, _activeTransition, _generation);
      }
    }
    _broadcast();
  }

  Future<void> next() => _queueAdvance(1);

  /// "Önceki parça" tuşu konumdan bağımsız olarak bir önceki parçaya gider.
  /// Şarkıyı başa sarma davranışı kaldırıldı; kullanıcı isteği bu yönde.
  Future<void> previous() => _queueAdvance(-1, absorbSeek: false);

  /// Art arda gelen dokunuşları 80 ms içinde tek hedefte birleştirir.
  /// Önceki kod her ara parçanın URI çözümünü ve ExoPlayer açılışını bekliyor,
  /// 5 next sonrası ilk parçada takılıp kalıyordu. Dokunuş sayısı korunur;
  /// yalnızca ara parçaların ağ işi atlanır.
  static const Duration _advanceIntentDebounce = Duration(milliseconds: 50);

  void _cancelAdvanceIntentBatch({bool preservePreview = false}) {
    _advanceCommitTimer?.cancel();
    _advanceCommitTimer = null;
    _advanceSteps = 0;
    _advanceBaseIndex = null;
    _advanceSeekAbsorbed = false;
    _advanceSeekOnly = false;
    _advancePreviewSilenced = false;
    _advancePreviewWasPlaying = false;
    if (!preservePreview) _advancePreviewing = false;
  }

  void _invalidateInFlightPlayback() {
    // Bekleyen _playAt() artık geçerli değil. generation değişince stale
    // kontrolü onu durdurur; yeni hedef kendi _playAt() çağrısını yapar.
    _generation++;
  }

  /// Saf mantık: bildirimdeki ileri tuşunun kuyruk sonunda görünüp görünmeyeceği.
  static bool advanceAvailable({
    required int index,
    required int length,
    required bool repeatAll,
    required bool radioUsable,
  }) =>
      length > 0 &&
      (index + 1 < length || repeatAll || radioUsable);

  /// Saf mantık: bildirimdeki geri tuşunun ilk parçada görünüp görünmeyeceği.
  static bool retreatAvailable({
    required int index,
    required int length,
    required bool repeatAll,
  }) =>
      length > 0 && (index > 0 || repeatAll);

  /// Saf mantık: geri dokunuşu başa dönme olarak yutup yutmayacağı.
  /// `absorbSeek: false` (önceki parça tuşu) konum ne olursa olsun yutmaz.
  static bool shouldAbsorbSeek({
    required bool absorbSeek,
    required int delta,
    required Duration position,
  }) =>
      absorbSeek && delta < 0 && position > const Duration(seconds: 4);

  /// Saf mantık: next/prev dokunuşlarının net hedef indeksi. `seekAbsorbed`
  /// ilk geri dokunuşunun "başa dön" olarak tüketildiğini bildirir.
  static int advanceTargetIndex({
    required int base,
    required int steps,
    required bool seekAbsorbed,
    required int length,
    required RepeatMode repeatMode,
  }) {
    if (length <= 0) return -1;
    final effective = seekAbsorbed ? steps + 1 : steps;
    if (repeatMode == RepeatMode.all) {
      return ((base + effective) % length + length) % length;
    }
    return (base + effective).clamp(0, length - 1);
  }

  /// Önizleme hedefi çoktan `_index`'e yazdığı için normal next'te
  /// `target == _index` doğaldır. Yalnızca kuyruk sonu genişlemediyse aynı
  /// parçayı yeniden açmadan çalmaya devam edilir.
  static bool keepCurrentOnAdvance({
    required bool queueEndRequested,
    required bool targetEqualsCurrent,
    required bool playing,
  }) =>
      queueEndRequested && targetEqualsCurrent && playing;

  int _advanceTargetIndex(
    int base,
    int steps, {
    required bool seekAbsorbed,
  }) =>
      advanceTargetIndex(
        base: base,
        steps: steps,
        seekAbsorbed: seekAbsorbed,
        length: _queue.length,
        repeatMode: _repeatMode,
      );

  Future<void> _queueAdvance(int delta, {bool absorbSeek = true}) async {
    debugPrint('CTNOTIF advance delta=$delta pos=${_player.position} idx=$_index');
    if (delta == 0 || _queue.isEmpty) return;

    // Tüm durum güncellemesi await öncesinde, tek senkron adımda yapılır.
    // Peş peşe dokunuşlar aynı grubun basamaklarını biriktirir; stopActive()
    // beklenmediği için tuşlar kilitli hissettirmez.
    final startingBatch = _advanceCommitTimer == null;
    if (startingBatch) {
      _advanceBaseIndex = _index;
      _advanceSteps = 0;
      _advanceSeekOnly = false;
      _advancePreviewSilenced = false;
      _advancePreviewWasPlaying = _player.playing;
      _advanceSeekAbsorbed = shouldAbsorbSeek(
        absorbSeek: absorbSeek,
        delta: delta,
        position: _player.position,
      );
    }

    _advanceSteps += delta;
    _applyAdvancePreview();

    _advanceCommitTimer?.cancel();
    _advanceCommitTimer = Timer(_advanceIntentDebounce, () {
      _advanceCommitTimer = null;
      final base = _advanceBaseIndex ?? _index;
      final steps = _advanceSteps;
      final seekAbsorbed = _advanceSeekAbsorbed;
      final seekOnly = _advanceSeekOnly;
      final alreadySilenced = _advancePreviewSilenced;
      final wasPlaying = _advancePreviewWasPlaying;
      _advanceSteps = 0;
      _advanceBaseIndex = null;
      _advanceSeekAbsorbed = false;
      _advanceSeekOnly = false;
      _advancePreviewSilenced = false;
      _advancePreviewWasPlaying = false;
      if (steps != 0) {
        unawaited(_commitAdvance(
          base: base,
          steps: steps,
          seekAbsorbed: seekAbsorbed,
          seekOnly: seekOnly,
          alreadySilenced: alreadySilenced,
          wasPlaying: wasPlaying,
        ));
      }
    });
  }

  /// Dokunma anında hedef parçanın meta verisini/aktif satırını gösterir.
  /// Eski motoru durdurmak için await yapılmaz; önce "buffering" durumu
  /// yayınlanır, böylece bildirim/kapsül ve oynatıcı aynı anda güncellenir.
  void _applyAdvancePreview() {
    final base = _advanceBaseIndex ?? _index;
    final target = _advanceTargetIndex(
      base,
      _advanceSteps,
      seekAbsorbed: _advanceSeekAbsorbed,
    );
    final effective = _advanceSeekAbsorbed ? _advanceSteps + 1 : _advanceSteps;
    _advanceSeekOnly = effective == 0 && _advanceSteps < 0;

    if (target < 0 || target == _index) return;
    _advancePreviewing = true;
    _forcePositionZero = true;
    _advancePreviewSilenced = true;
    _lastActivePosition = null;
    _lastBroadcastSecond = -1;
    _invalidateInFlightPlayback();
    // Komut anında iletilir; kaynak açılışında ikinci stop gönderilmez.
    unawaited(_player.stopActive());
    _index = target;
    final track = _queue[target];
    _publishMediaItem(track);
    // Eski motor hâlâ eski saniyeyi üretiyor. UI akışına 0 göndererek
    // başlık/kapak/süre üçü aynı anda sıfırlanır.
    _positionCtrl.add(Duration.zero);
    _broadcast();
    notifyListeners();
    unawaited(_preloadArtwork(track));
  }

  Future<void> _commitAdvance({
    required int base,
    required int steps,
    required bool seekAbsorbed,
    required bool seekOnly,
    required bool alreadySilenced,
    required bool wasPlaying,
  }) async {
    try {
      if (_queue.isEmpty) {
        _loading = false;
        return;
      }

      // Otomatik geçiş/shuffle sürüyorsa kısa bekler; uzun ağ işine bağlanmaz.
      final waitDeadline =
          DateTime.now().add(const Duration(milliseconds: 400));
      while ((_advancing || _shuffleBusy) &&
          DateTime.now().isBefore(waitDeadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      if (seekOnly) {
        _invalidateInFlightPlayback();
        await _player.seek(Duration.zero);
        _loading = false;
        _opening = false;
        return;
      }

      var target = _advanceTargetIndex(
        base,
        steps,
        seekAbsorbed: seekAbsorbed,
      );

      // İleri yönde kuyruk sonu aşıldıysa öneri isteğini kısa süre bekler.
      // Genişleme yetişmezse aynı parçayı sıfırlamak yerine çalmaya devam et.
      final effective = seekAbsorbed ? steps + 1 : steps;
      final queueEndRequested = base + effective >= _queue.length &&
          _repeatMode != RepeatMode.all &&
          _radioUsable;
      if (queueEndRequested) {
        await _extendRadio().timeout(
          const Duration(seconds: 3),
          onTimeout: () {},
        );
        target = _advanceTargetIndex(
          base,
          steps,
          seekAbsorbed: seekAbsorbed,
        );
      }

      if (target < 0) return;
      // Önizleme _index'i hedefe çoktan taşıdı. Yalnızca kuyruk sonunda yeni
      // öneri gelmediyse aynı parçayı sıfırlama; normal next'te mutlaka aç.
      if (keepCurrentOnAdvance(
        queueEndRequested: queueEndRequested,
        targetEqualsCurrent: target == _index,
        // Önizleme aktif motoru susturduysa _player.playing artık false'tur.
        // Karar, dokunuş anındaki duruma göre verilmelidir.
        playing: wasPlaying,
      )) {
        // Çok basamaklı kuyruk sonu geçişinde önizleme motoru durdurmuş olabilir;
        // hedef parçayı yeniden açmadan sessiz kalmayı önle.
        if (alreadySilenced) {
          await _playAt(
            target,
            resumeAt: Duration.zero,
            alreadySilenced: true,
            fromAdvance: true,
          );
        } else {
          _loading = false;
        }
        return;
      }
      if (target != _index) {
        _invalidateInFlightPlayback();
        _index = target;
        _publishMediaItem(_queue[target]);
      }
      await _playAt(
        target,
        resumeAt: Duration.zero,
        alreadySilenced: alreadySilenced,
        fromAdvance: true,
      );
    } finally {
      // Önizleme konumu yeni kaynak açılana kadar korunur. Kaynak açıldıktan
      // sonra gerçek konumu tekrar yayınla; aksi halde eski saniye görünür.
      _advancePreviewing = false;
      if (!_forcePositionZero) _positionCtrl.add(_player.position);
      _broadcast();
      notifyListeners();
    }
  }

  @override
  Future<void> seek(Duration position) => _player.seek(position);

  /// Oda senkronunun mikro kayma düzeltmesi. Normal çalmada 1.0 kalır.
  @override
  Future<void> setSpeed(double rate) => _player.setSpeed(rate);

  void setRadioMode(bool value) {
    if (_radioMode == value) return;
    _radioMode = value;
    _publishModeState();
  }

  /// Geriye uyumlu takma ad. Tercih kalıcı hale getirilir.
  void toggleShuffle() => setShuffleEnabled(!_shuffleEnabled);

  bool get _radioUsable => _radioMode && Library.instance.radioEnabled;

  void setShuffleEnabled(bool value) {
    _shuffleEnabled = value;
    if (_queue.length >= 2) {
      _shuffleBusy = true;
      try {
        _applyShuffle(enabled: value);
        _publishQueue();
      } finally {
        _shuffleBusy = false;
      }
    }
    unawaited(_saveBool('ct.shuffle', value));
    _publishModeState();
  }

  /// Kuyruğu karıştırır veya orijinal sıraya döndürür. Aktif parça korunur.
  void _applyShuffle({required bool enabled}) {
    if (_queue.length < 2) {
      _shuffleMode = false;
      return;
    }
    if (!enabled) {
      if (!_shuffleMode) return;
      final active = current;
      _queue = _originalQueue;
      final restored = _queue.indexWhere((track) => track.id == active?.id);
      _index = restored >= 0 ? restored : 0;
      _shuffleMode = false;
      return;
    }
    if (_shuffleMode) return;
    final active = current;
    final rest = _queue.where((track) => track.id != active?.id).toList()
      ..shuffle();
    _queue = List<Track>.unmodifiable([
      if (active != null) active,
      ...rest,
    ]);
    if (active != null) _index = 0;
    _shuffleMode = true;
  }

  /// off -> all -> one -> off sırasıyla döner.
  void cycleRepeatMode() =>
      unawaited(setRepeatMode(_nextRepeatMode(_repeatMode)));

  RepeatMode _nextRepeatMode(RepeatMode mode) => switch (mode) {
        RepeatMode.off => RepeatMode.all,
        RepeatMode.all => RepeatMode.one,
        RepeatMode.one => RepeatMode.off,
      };

  /// [RepeatMode] alır. `BaseAudioHandler.setRepeatMode` ile aynı isimde
  /// olduğu için parametre `Object?` olarak genişletildi; MediaSession'dan
  /// gelen `AudioServiceRepeatMode` da aynı yolla çevrilir.
  @override
  Future<void> setRepeatMode(Object? repeatMode) async {
    final mode = _coerceRepeatMode(repeatMode);
    if (mode == null || _repeatMode == mode) return;
    _repeatMode = mode;
    _publishModeState();
    await _saveString('ct.repeatMode', mode.name);
  }

  RepeatMode? _coerceRepeatMode(Object? value) {
    if (value is RepeatMode) return value;
    if (value is AudioServiceRepeatMode) {
      return switch (value) {
        AudioServiceRepeatMode.none => RepeatMode.off,
        AudioServiceRepeatMode.all => RepeatMode.all,
        AudioServiceRepeatMode.one => RepeatMode.one,
        _ => null,
      };
    }
    return null;
  }

  /// Ses kalitesini değiştirir, aktif parçayı aynı pozisyondan yeni URI ile
  /// yeniden açar ve çözülmüş adres önbelleğini temizler.
  Future<void> setQuality(String quality) async {
    if (quality.isEmpty) return;
    final position = _player.position;
    final hasTrack = current != null;
    _preloaded.clear();

    YoutubeService.instance.setQuality(quality);
    // Ayarlar ekranı 'veryhigh' anahtarını kullanır; player 'lossless' da
    // gösterebilir. İki ekranı aynı değerde tut.
    final settingsQuality = quality == 'lossless' ? 'veryhigh' : quality;
    if (SettingsService.instance.ready &&
        SettingsService.instance.audioQuality != settingsQuality) {
      await SettingsService.instance.setAudioQuality(settingsQuality);
    }
    YoutubeService.instance.clearCache();
    _quality = YoutubeService.instance.quality;
    unawaited(_saveString('ct.quality', _quality));

    if (hasTrack) {
      await _playAt(_index, resumeAt: position);
    }
    _publishModeState();
  }

  Future<void> _restorePreferences() {
    if (_prefsReady) return Future<void>.value();
    return _prefsFuture ??= _doRestorePreferences();
  }

  Future<void> _doRestorePreferences() async {
    try {
      _prefs = await SharedPreferences.getInstance();
      final prefs = _prefs!;
      _shuffleEnabled = prefs.getBool('ct.shuffle') ?? false;
      _repeatMode = _decodeRepeatMode(prefs.getString('ct.repeatMode'));
      final quality = prefs.getString('ct.quality');
      if (quality != null && quality.isNotEmpty) _quality = quality;
    } catch (_) {
      // Okunamayan depolama: varsayılanlarla devam et.
    }
    _prefsReady = true;
  }

  RepeatMode _decodeRepeatMode(String? stored) => switch (stored) {
        'all' => RepeatMode.all,
        'one' => RepeatMode.one,
        _ => RepeatMode.off,
      };

  Future<void> _saveBool(String key, bool value) async {
    if (!_prefsReady) await _restorePreferences();
    try {
      await _prefs?.setBool(key, value);
    } catch (_) {}
  }

  Future<void> _saveString(String key, String value) async {
    if (!_prefsReady) await _restorePreferences();
    try {
      await _prefs?.setString(key, value);
    } catch (_) {}
  }

  /// Kapak dosyasını bir kez indirir ve medya oturumuna yerel URI verir.
  /// Aktif parça ise başlık/görsel çiftinin aynı anda yenilenmesi için
  /// MediaItem yeniden yayınlanır.
  Future<void> _preloadArtwork(Track track) async {
    final id = track.id;
    final url = track.thumb;
    if (id.isEmpty || url.isEmpty || _localArtwork.containsKey(id)) return;
    final uri = await ArtworkCache.instance.cache(url);
    if (uri == null) return;
    _localArtwork[id] = uri;
    if (_localArtwork.length > 120) {
      _localArtwork.remove(_localArtwork.keys.first);
    }
    if (current?.id == id) {
      _publishMediaItem(track);
      _broadcast();
      notifyListeners();
    }
  }

  Future<void> _preloadUpcoming() async {
    // Kapak, ses tamponu kadar kritik: geçişte eski görsel kalmaması için
    // aynı hedefler önceden indirilir.
    for (final track in <Track>[
      if (_index < _queue.length) _queue[_index],
      if (_index > 0) _queue[_index - 1],
      for (var offset = 1;
          offset <= preloadLookahead(mobileData: YoutubeService.instance.mobileData) &&
              _index + offset < _queue.length;
          offset++)
        _queue[_index + offset],
    ]) {
      unawaited(_preloadArtwork(track));
    }
    // Mobil veride ileri hazırlık bir parçayla sınırlı; Wi-Fi'de iki parça.
    // Aktif parçanın ikinci kopyası ve önceki parça her iki profilde de hazır
    // tutulur: next() ve prev() aynı hızda çalışır.
    final lookahead =
        preloadLookahead(mobileData: YoutubeService.instance.mobileData);
    final targets = <Track>[
      for (var offset = 1;
          offset <= lookahead && _index + offset < _queue.length;
          offset++)
        _queue[_index + offset],
      // Bu parçadan prev() yapıldığında geri dönülecek motor budur. Aktif
      // parçayı bilerek atlamıyoruz; havuzdaki kopya tüketilmiş olabilir.
      if (_index < _queue.length) _queue[_index],
      if (_index > 0) _queue[_index - 1],
    ];
    final workerLimit = preloadWorkers(
      mobileData: YoutubeService.instance.mobileData,
    );
    for (final upcoming in targets) {
      if (_activePreloads >= workerLimit) break;
      final id = upcoming.id;
      if (id.isEmpty) continue;
      if (_preloaded.contains(id)) continue;
      if (DownloadService.instance.savedPathOf(id) != null) continue;
      _activePreloads++;
      try {
        final uri = await _resolveTrack(upcoming, priority: false);
        // Yalnızca adresi değil, ilk tamponu da hazırla: farklı parçaya geçiş
        // böylece yeni akışı beklemeden hazır motoru çalar.
        var ok = await _player.prepare(
          uri,
          headers: _headersFor(uri),
          poolKey: id,
        );
        // İmzalı adres bayatsa ExoPlayer boş tamponla döner. URI'yi düşürüp
        // taze adresle bir kez daha dene; aksi halde next() yolda kalır.
        if (!ok) {
          YoutubeService.instance.dropUri(id);
          // Arka plan yeniden çözümü semaphore kuyruğunda kalmalı; dokunma
          // anında açılan öncelikli yolu tekeline almasın.
          final fresh = await _resolveTrack(upcoming, priority: false);
          ok = await _player.prepare(
            fresh,
            headers: _headersFor(fresh),
            poolKey: id,
          );
        }
        if (!ok) continue;
        _preloaded.add(id);
        if (_preloaded.length > 120) {
          _preloaded.remove(_preloaded.first);
        }
      } catch (_) {
      } finally {
        _activePreloads--;
      }
    }
  }

  void _publishQueue() {
    queue.add(_queue.map(_toMediaItem).toList());
  }

  MediaItem _toMediaItem(Track track) => MediaItem(
        id: track.id,
        title: track.title,
        artist: track.artist,
        album: track.artist,
        // Yerel kapak varsa kilit ekranı/bildirim anında güncellenir; uzak
        // URI her geçişte yeniden indirildiği için eski görsel kalıyordu.
        artUri: _localArtwork[track.id] ?? Uri.tryParse(track.thumb),
        duration: track.duration,
        // Arayüz/Android Auto bu alanlardan mod durumunu okuyabilir.
        extras: <String, dynamic>{
          'ct.repeatMode': _repeatMode.name,
          'ct.shuffle': _shuffleEnabled,
          'ct.radio': _radioMode,
          'ct.quality': _quality,
        },
      );

  /// Yalnızca aktif parçayı yayınla. Kuyruk listesi yalnızca gerçekten
  /// değiştiğinde gönderilir; her geçişte 200 öğeyi yeniden seri hale
  /// getirmek bildirim/kapsül başlığını geciktiriyordu.
  void _publishMediaItem(Track track) {
    mediaItem.add(_toMediaItem(track));
  }

  /// Mod/kalite değişince MediaItem.extras ve playbackState'i yeniler.
  void _publishModeState() {
    final active = current;
    if (active != null) mediaItem.add(_toMediaItem(active));
    _publishQueue();
    _broadcast();
  }

  int _errorCode(String? code) => switch (code) {
        'blocked' => 1,
        'offline' => 2,
        'stream' => 3,
        _ => 0,
      };

  AudioProcessingState _mapState() {
    if (_error != null) return AudioProcessingState.error;
    // Bayat URI kurtarmasında motor eski kaynağı PLAYING raporlayabilir;
    // taze çözüm tamamlanana kadar medya oturumunu buffering göster.
    if (_loading || _opening || _recovering || _advancePreviewing) {
      return AudioProcessingState.buffering;
    }
    return switch (_player.status) {
      PlaybackStatus.idle => AudioProcessingState.idle,
      PlaybackStatus.loading => AudioProcessingState.loading,
      PlaybackStatus.buffering => AudioProcessingState.buffering,
      PlaybackStatus.ready => AudioProcessingState.ready,
      PlaybackStatus.completed => AudioProcessingState.completed,
    };
  }

  /// Kitaplıktaki beğeni değişirse bildirim kontrolünü yeniden yayınla.
  void _onLibraryChanged() => _broadcast();

  void _syncInactivityTimer() {
    final active = _player.playing ||
        _loading ||
        _opening ||
        _advancing ||
        _recovering ||
        _advancePreviewing;
    if (active) {
      _inactivityTimer?.cancel();
      _inactivityTimer = null;
      return;
    }
    _inactivityTimer ??= Timer(_inactivityLimit, () {
      _inactivityTimer = null;
      unawaited(_forceStopDueToInactivity());
    });
  }

  Future<void> _forceStopDueToInactivity() async {
    if (_player.playing ||
        _loading ||
        _opening ||
        _advancing ||
        _recovering ||
        _advancePreviewing) {
      return;
    }
    try {
      await _player.pause();
    } catch (_) {}
    try {
      await stop();
    } catch (_) {}
    try {
      await SystemNavigator.pop();
    } catch (_) {}
  }

  void _broadcast() {
    final track = current;
    final liked = track != null && Library.instance.isLiked(track.id);
    final controls = <MediaControl>[
      if (hasPrevious) MediaControl.skipToPrevious,
      if (_player.playing) MediaControl.pause else MediaControl.play,
      if (hasNext) MediaControl.skipToNext,
      MediaControl.custom(
        androidIcon: liked
            ? 'drawable/ic_favorite'
            : 'drawable/ic_favorite_border',
        label: liked ? 'Beğeniyi kaldır' : 'Beğen',
        name: 'like',
      ),
    ];
    final playIndex = hasPrevious ? 1 : 0;
    final compact = <int>[
      playIndex,
      if (hasNext) playIndex + 1,
    ].where((i) => i < controls.length).toList();

    playbackState.add(playbackState.value.copyWith(
      processingState: _mapState(),
      playing: _player.playing &&
          !_loading &&
          !_opening &&
          !_recovering &&
          !_advancePreviewing &&
          _error == null,
      updatePosition: _player.position,
      bufferedPosition: _player.buffered,
      speed: _player.speed,
      controls: controls,
      androidCompactActionIndices: compact,
      systemActions: const {
        MediaAction.seek,
        MediaAction.seekForward,
        MediaAction.seekBackward,
      },
      repeatMode: switch (_repeatMode) {
        RepeatMode.off => AudioServiceRepeatMode.none,
        RepeatMode.all => AudioServiceRepeatMode.all,
        RepeatMode.one => AudioServiceRepeatMode.one,
      },
      shuffleMode: _shuffleEnabled
          ? AudioServiceShuffleMode.all
          : AudioServiceShuffleMode.none,
      queueIndex: _index >= 0 ? _index : null,
      errorCode: _error == null ? null : _errorCode(_error),
      errorMessage: errorMessage,
    ));
    _syncInactivityTimer();
    notifyListeners();
  }

  /// AudioService/medya tuşu `play` komutu her zaman çalmaya başlatır.
  /// toggle yalnızca kullanıcı dokunuşunda kullanılır; aksi halde zaten
  /// çalan parça medya tuşuyla duraklatılırdı.
  @override
  Future<void> play() => resume();

  @override
  Future<void> pause() async {
    _userPaused = true;
    _stopStallWatch();
    await _player.pause();
    _broadcast();
  }

  @override
  Future<void> skipToNext() {
    debugPrint('CTNOTIF skipToNext');
    return next();
  }

  @override
  Future<void> skipToPrevious() {
    debugPrint('CTNOTIF skipToPrevious');
    return previous();
  }

  @override
  Future<void> click([MediaButton button = MediaButton.media]) async {
    debugPrint('CTNOTIF click $button');
    switch (button) {
      case MediaButton.media:
        await toggle();
      case MediaButton.next:
        await next();
      case MediaButton.previous:
        await previous();
    }
  }

  @override
  Future<dynamic> customAction(String name,
      [Map<String, dynamic>? extras]) async {
    if (name == 'like') {
      final track = current;
      if (track != null) await Library.instance.toggleLike(track);
      _broadcast();
      return null;
    }
    if (name == 'repeat') {
      cycleRepeatMode();
      return null;
    }
    if (name == 'shuffle') {
      toggleShuffle();
      return null;
    }
    if (name == 'radio') {
      setRadioMode(!_radioMode);
      return null;
    }
    if (name == 'quality') {
      final value = extras?['quality'];
      if (value is String) await setQuality(value);
      return null;
    }
    return super.customAction(name, extras);
  }

  void toggleLikeCurrent() {
    final track = current;
    if (track != null) unawaited(Library.instance.toggleLike(track));
  }
}
