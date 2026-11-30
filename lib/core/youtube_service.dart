import 'dart:async';
import 'dart:convert';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:http/http.dart' as http;
import 'package:youtube_explode_dart/youtube_explode_dart.dart';

import 'async_helpers.dart';
import 'models.dart';
import 'settings_service.dart';

/// YouTube oturumu/robot doğrulaması istediğinde atılır.
class AudioBlocked implements Exception {
  const AudioBlocked(this.id, this.reason);

  final String id;
  final String reason;

  @override
  String toString() {
    final detail = reason.isEmpty ? '' : ' ($reason)';
    return 'Bu ses akışı şu anda oynatılamıyor$detail. Lütfen tekrar deneyin.';
  }
}

/// Tek bir arama sorgusunun sonuçları ve alınma zamanı.
class _CachedSearch {
  const _CachedSearch(this.results, this.at);

  final List<Track> results;
  final DateTime at;
}

/// Kalite seçiminin gerçek itag kısıtı ve bitrate eğilimi.
class _QualitySpec {
  const _QualitySpec(this.itags, this.preferHighestBitrate);

  final List<int> itags;
  final bool preferHighestBitrate;
}

/// Sanatçı şarkılarının ayrı bir çalma listesi olarak sunulması için model.
/// UI bu değeri doğrudan çalma listesi detayına bağlayabilir.
class ArtistPlaylist {
  const ArtistPlaylist({
    this.info,
    this.tracks = const <Track>[],
  });

  final PlaylistInfo? info;
  final List<Track> tracks;
}

/// Arama, liste, sanatçı ve ses akışı çözümlemesi.
/// Önce doğrudan YouTube'a bakılır; robot doğrulaması/engel durumunda
/// birden fazla herkese açık Invidious örneğine yedeklenir. Arayüzde aracı
/// ayarı yoktur.
class YoutubeService {
  YoutubeService._() {
    unawaited(_watchConnectivity());
  }

  static final YoutubeService instance = YoutubeService._();

  final YoutubeExplode _yt = YoutubeExplode();

  static const Duration _requestTimeout = Duration(seconds: 6);
  static const Duration _invTimeout = Duration(seconds: 6);
  static const Duration _playlistTimeout = Duration(seconds: 15);
  static const Duration _resolveTimeout = Duration(seconds: 20);
  static const Duration _visitorTtl = Duration(minutes: 10);
  static const Duration _cacheTtl = Duration(minutes: 15);
  static const Duration _searchTtlWifi = Duration(minutes: 10);
  static const Duration _searchTtlMobile = Duration(minutes: 30);
  static const Duration _uriValidationTtl = Duration(seconds: 30);

  static const int _maxSearchResults = 50;
  static const int _maxSearchEntries = 40;

  /// Sırayla denen herkese açık Invidious örnekleri.
  static const List<String> _invBases = [
    'https://yt.chocolatemoo53.com',
    'https://yewtu.be',
    'https://inv.nadeko.net',
    'https://invidious.privacyredirect.com',
    'https://invidious.fdn.fr',
    'https://iv.ggtyler.dev',
  ];

  static const List<String> _pipedBases = [
    'https://pipedapi.kavin.rocks',
    'https://pipedapi.adminforge.de',
    'https://api.piped.private.coffee',
    'https://pipedapi.in.projectsegfau.lt',
  ];

  bool _mobileData = false;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;

  String? _visitorData;
  DateTime? _visitorDataAt;
  Future<String?>? _visitorFuture;

  // Toplu indirmede aynı anda çok fazla InnerTube isteği 429/timeout üretir.
  int _resolveSlots = 2;
  final List<Completer<void>> _resolveWaiters = <Completer<void>>[];

  /// Mobil veride arama/öneri yanıtları daha uzun önbellekte tutulur ve daha
  /// az yedek sunucuya başvurulur. Ses çözümlemesi kaliteyi düşürmez.
  bool get mobileData => _mobileData;

  static Duration searchTtlFor({required bool mobileData}) =>
      mobileData ? _searchTtlMobile : _searchTtlWifi;

  static int invBaseCount({required bool mobileData}) =>
      mobileData ? 2 : _invBases.length;

  /// Piped `/search` yanıtını parça listesine çevirir. Boş/bozuk yanıtta boş
  /// liste döner; arama zincirinde bir sonraki kaynak denenir.
  static List<Track> tracksFromPipedSearch(dynamic data) {
    if (data is! Map || data['items'] is! List) {
      return const <Track>[];
    }
    final tracks = <Track>[];
    for (final item in data['items'] as List) {
      if (item is! Map) continue;
      final url = item['url']?.toString() ?? '';
      final id = _videoIdFromPipedUrl(url) ??
          item['videoId']?.toString() ??
          item['id']?.toString() ??
          '';
      final title = item['title']?.toString().trim() ?? '';
      if (id.isEmpty || title.isEmpty) continue;

      final rawAuthorUrl = item['uploaderUrl']?.toString() ?? '';
      final channel = RegExp(r'/channel/([A-Za-z0-9_-]+)')
          .firstMatch(rawAuthorUrl)
          ?.group(1);
      final rawDuration = item['duration'];
      final seconds = rawDuration is num
          ? rawDuration.toInt()
          : int.tryParse(rawDuration?.toString() ?? '');
      final coverUrl = item['thumbnail']?.toString().trim() ?? '';
      tracks.add(
        Track(
          id: id,
          title: title,
          artist: item['uploaderName']?.toString().trim().isNotEmpty == true
              ? item['uploaderName']!.toString().trim()
              : item['author']?.toString().trim().isNotEmpty == true
                  ? item['author']!.toString().trim()
                  : 'Bilinmeyen',
          duration: seconds != null && seconds > 0
              ? Duration(seconds: seconds)
              : null,
          artistId: channel,
          coverUrl: coverUrl.isEmpty ? null : coverUrl,
        ),
      );
      if (tracks.length >= _maxSearchResults) break;
    }
    return List<Track>.unmodifiable(tracks);
  }

  static String? _videoIdFromPipedUrl(String url) {
    if (url.isEmpty) return null;
    final absolute = url.startsWith('http') ? url : 'https://piped.local$url';
    final query = Uri.tryParse(absolute)?.queryParameters['v'];
    if (query != null && query.isNotEmpty) return query;
    final match = RegExp(r'(?:v=|/vi/|embed/)([A-Za-z0-9_-]{11})')
        .firstMatch(url);
    return match?.group(1);
  }

  /// Arama sonuçları görünürken ısıtılacak adres sayısı. Mobil veride
  /// istek sayısını sınırlar, Wi-Fi'de dokunma anında çözüm kalmaz.
  static int prefetchLimit({required bool mobileData}) => mobileData ? 5 : 10;

  /// Arka planda düşük öncelikli çözüm sürerken kullanıcı dokunuşu bekleyen
  /// future'a bağlanmamalı; ayrı bir öncelikli çözüm semaphore'u atlar.
  static bool shouldBypassRunningResolve({
    required bool priority,
    required bool hasRunning,
    required bool runningIsPriority,
  }) =>
      priority && hasRunning && !runningIsPriority;

  Duration get searchTtl => searchTtlFor(mobileData: _mobileData);

  List<String> get _activeInvBases => _invBases
      .take(invBaseCount(mobileData: _mobileData))
      .toList(growable: false);

  Future<void> _watchConnectivity() async {
    try {
      final connectivity = Connectivity();
      final initial = await connectivity.checkConnectivity();
      _setConnectivity(initial);
      await _connectivitySub?.cancel();
      _connectivitySub =
          connectivity.onConnectivityChanged.listen(_setConnectivity);
    } catch (_) {
      _mobileData = false;
    }
  }

  void _setConnectivity(List<ConnectivityResult> results) {
    final hasMobile = results.contains(ConnectivityResult.mobile);
    final hasWifi = results.contains(ConnectivityResult.wifi) ||
        results.contains(ConnectivityResult.ethernet);
    final next = hasMobile && !hasWifi;
    if (next == _mobileData) return;
    _mobileData = next;
    // Ağ değişince arama önbelleğinin TTL'i de değişir; eski kayıtlar yine
    // kendi yaşlarına göre değerlendirilir, ek istek yapılmaz.
  }

  final Map<String, Uri> _cache = {};
  final Map<String, DateTime> _cachedAt = {};
  final Map<String, DateTime> _uriCheckedAt = {};

  /// Aynı parça için prefetch ve oynatma mümkün olduğunda tek çözümü paylaşır.
  /// Arka planda düşük öncelikli çözüm sürerken kullanıcı dokunursa ikinci,
  /// öncelikli çözüm başlatılır; bekleyen arka plan future'ı semaphore
  /// kuyruğunda olduğu için ona bağlanmak dokunmayı geciktiriyordu.
  final Map<String, Future<Uri>> _resolving = {};
  final Map<String, bool> _resolvingPriority = {};
  final Map<String, String> _playability = {};
  final Map<String, Set<String>> _playabilityStatuses = {};
  final Map<String, String> _resolveDebug = {};
  final Map<String, _CachedSearch> _searchCache = {};
  final Map<String, List<Track>> _relatedCache = {};

  /// Null ise SettingsService değeri kullanılır; aksi halde kullanıcı
  /// [setQuality] ile servis seviyesinde kaliteyi değiştirmiştir.
  String? _qualityOverride;
  String? _lastQuality;

  /// 403/410/404 gibi durumlarda imzalı URI bayattır.
  static const Set<int> _staleUriStatuses = {403, 404, 410};

  /// Aktif ses kalitesi. `veryhigh` ayarı `lossless` olarak normalleştirilir.
  /// Ayar ekranından değişen kalite de burada yakalanıp URI önbelleğini
  /// geçersiz kılar.
  String get quality {
    final raw = _qualityOverride ??
        (SettingsService.instance.ready
            ? SettingsService.instance.audioQuality
            : 'high');
    final normalized = _normalizeQuality(raw);
    final previous = _lastQuality;
    if (previous != null && previous != normalized) {
      clearCache();
    }
    _lastQuality = normalized;
    return normalized;
  }

  /// Kaliteyi değiştirir ve çözülmüş URI önbelleğini geçersiz kılar.
  void setQuality(String value) {
    final next = _normalizeQuality(value);
    if (_qualityOverride == next) return;
    _qualityOverride = next;
    _lastQuality = next;
    clearCache();
  }

  static String _normalizeQuality(String value) {
    switch (value.toLowerCase().trim()) {
      case 'low':
        return 'low';
      case 'medium':
        return 'medium';
      case 'lossless':
      case 'veryhigh':
        return 'lossless';
      case 'high':
      default:
        return 'high';
    }
  }

  static const Map<String, _QualitySpec> _qualitySpec = {
    // Opus 48/64k veya m4a 128k.
    'low': _QualitySpec([249, 250, 140], false),
    // Opus ~160k (251) veya AAC 256k (141).
    'medium': _QualitySpec([251, 141], true),
    // 251 ve varsa en yüksek bitrate'li saf ses akışı.
    'high': _QualitySpec([251], true),
    // 141/251 öncelikli; yoksa en yüksek bitrate (hi-res/HDR) akışı.
    'lossless': _QualitySpec([141, 251], true),
  };

  /// Windows'ta just_audio Media Foundation kullanır; WebM/Opus (itag
  /// 249/250/251) genelde oynatılamaz. Yalnızca Windows'ta AAC itag'lerine
  /// (140/141) zorlanır, diğer platformların seçimi değişmez.
  static bool get _isWindows => defaultTargetPlatform == TargetPlatform.windows;

  static _QualitySpec _specFor(String quality) {
    final base = _qualitySpec[quality] ?? _qualitySpec['high']!;
    if (!_isWindows) return base;
    final itags = switch (quality) {
      'low' => const <int>[140],
      'medium' => const <int>[140, 141],
      _ => const <int>[141, 140],
    };
    return _QualitySpec(itags, base.preferHighestBitrate);
  }

  static bool _windowsPlayableFormat(Map format) {
    if (!_isWindows) return true;
    final mime =
        (format['mimeType'] ?? format['type'] ?? '').toString().toLowerCase();
    if (mime.contains('webm') ||
        mime.contains('opus') ||
        mime.contains('ogg')) {
      return false;
    }
    final container = (format['container'] ?? '').toString().toLowerCase();
    return !container.contains('webm') && !container.contains('ogg');
  }

  static bool _windowsPlayableStream(dynamic stream) {
    if (!_isWindows) return true;
    final container = stream.container?.toString().toLowerCase() ?? '';
    if (container.contains('webm') || container.contains('ogg')) return false;
    final codec = stream.audioCodec?.toString().toLowerCase() ?? '';
    return !codec.contains('opus');
  }

  /// Invidious örneklerini eşzamanlı dener; ilk başarılı JSON döner.
  /// Sıralı denemede ilk üç örnek yanıt vermediğinde arama/öneri de 18 sn
  /// bekliyordu; artık en yavaş tek örnek kadar sürer.
  Future<dynamic> _invGet(String path) => firstSuccess<dynamic>([
        for (final base in _activeInvBases) _invGetBase(base, path),
      ]);

  Future<dynamic> _invGetBase(String base, String path) async {
    try {
      final response =
          await http.get(Uri.parse('$base$path')).timeout(_invTimeout);
      if (response.statusCode != 200) return null;
      return jsonDecode(response.body);
    } catch (_) {
      return null;
    }
  }

  /// Mobil veride Invidious örnekleri çoğu zaman kapalı/captcha verir. Piped
  /// araması yalnızca birincil YouTube ve Invidious başarısızsa devreye girer.
  Future<List<Track>> _pipedSearch(String q) async {
    final path = '/search?q=${Uri.encodeQueryComponent(q)}&filter=videos';
    final data = await firstSuccess<dynamic>([
      for (final base in _pipedBases) _pipedGetJson(base, path),
    ]);
    return tracksFromPipedSearch(data);
  }

  Future<dynamic> _pipedGetJson(String base, String path) async {
    try {
      final response =
          await http.get(Uri.parse('$base$path')).timeout(_invTimeout);
      if (response.statusCode != 200) return null;
      return jsonDecode(response.body);
    } catch (_) {
      return null;
    }
  }

  /// Invidious video/search kaydını [Track]'a çevirir. Geçersizse null.
  Track? _trackFromInv(Map m) {
    final id = (m['videoId'] ?? m['id'])?.toString() ?? '';
    final title = m['title']?.toString().trim() ?? '';
    if (id.isEmpty || title.isEmpty) return null;

    final author = m['author']?.toString().trim() ?? '';
    final rawAuthorId = m['authorId'];
    final artistId =
        (rawAuthorId is String && rawAuthorId.isNotEmpty) ? rawAuthorId : null;

    Duration? duration;
    final rawLength = m['lengthSeconds'];
    final seconds = rawLength is num
        ? rawLength.toInt()
        : int.tryParse(rawLength?.toString() ?? '');
    if (seconds != null && seconds > 0) duration = Duration(seconds: seconds);

    String? coverUrl;
    final thumbs = m['videoThumbnails'] ?? m['thumbnails'];
    if (thumbs is List) {
      String urlOf(dynamic t) =>
          t is Map ? (t['url']?.toString() ?? '') : (t is String ? t : '');
      for (final quality in const ['medium', 'high', 'standard', 'default']) {
        for (final t in thumbs) {
          if (t is! Map || t['quality']?.toString() != quality) continue;
          final url = urlOf(t);
          if (url.isNotEmpty) {
            coverUrl = url;
            break;
          }
        }
        if (coverUrl != null) break;
      }
      coverUrl ??= thumbs.map(urlOf).firstWhere(
            (u) => u.isNotEmpty,
            orElse: () => '',
          );
      if (coverUrl.isEmpty) coverUrl = null;
    }

    return Track(
      id: id,
      title: title,
      artist: author.isEmpty ? 'Bilinmeyen' : author,
      duration: duration,
      artistId: artistId,
      coverUrl: coverUrl,
    );
  }

  Track _fromVideo(Video video) {
    // Kapak URL'ini açıkça taşı: transit/yedek kaynaklarda `Track.thumb`
    // varsayılan YouTube host'una erişilemediğinde görsel boş kalıyordu.
    // Liste/küçük kapak için mqdefault yeterli; büyük player görseli de
    // Track.artwork üzerinden orijinal adresi kullanabilir.
    final thumb = video.thumbnails.mediumResUrl;
    return Track(
      id: video.id.value,
      title: video.title,
      artist: video.author,
      duration: video.duration,
      artistId: video.channelId.value.isEmpty ? null : video.channelId.value,
      coverUrl: thumb.isEmpty ? null : thumb,
    );
  }

  /// Arama sonuçları 10 dakika önbellekte tutulur. [refresh] yalnızca
  /// pull-to-refresh gibi kullanıcı kaynaklı yenilemelerde true geçilir.
  Future<List<Track>> search(
    String query, {
    int limit = 24,
    bool refresh = false,
  }) async {
    final q = query.trim();
    if (q.isEmpty) return const <Track>[];

    final key = q.toLowerCase();
    if (!refresh) {
      final cached = _searchCache[key];
      if (cached != null && DateTime.now().difference(cached.at) <= searchTtl) {
        return cached.results.take(limit).toList();
      }
    }

    final results = await _fetchSearch(q);
    _searchCache[key] = _CachedSearch(
      List<Track>.unmodifiable(results),
      DateTime.now(),
    );
    if (_searchCache.length > _maxSearchEntries) {
      _searchCache.remove(_searchCache.keys.first);
    }
    return results.take(limit).toList();
  }

  Future<List<Track>> _fetchSearch(String q) async {
    try {
      final videos = await _yt.search.search(q).timeout(_requestTimeout);
      final found = videos
          .map(_fromVideo)
          .where((track) => track.id.isNotEmpty && track.title.isNotEmpty)
          .take(_maxSearchResults)
          .toList();
      if (found.isNotEmpty) return found;
    } catch (_) {
      // Robot doğrulaması: Invidious aramasına geç.
    }

    final data = await _invGet(
      '/api/v1/search?q=${Uri.encodeQueryComponent(q)}&type=video',
    );
    if (data is List) {
      final tracks = data
          .whereType<Map>()
          .map(_trackFromInv)
          .whereType<Track>()
          .where((track) => track.id.isNotEmpty && track.title.isNotEmpty)
          .take(_maxSearchResults)
          .toList();
      if (tracks.isNotEmpty) return tracks;
    }

    // Mobil veride Invidious örnekleri ya kapalı ya da captcha sayfası
    // döndürüyor. Piped yedeği arama sonucunu kurtarır; ek istek yalnızca
    // önce iki kaynak da boş kaldığında yapılır.
    final piped = await _pipedSearch(q);
    return piped;
  }

  /// Arama önbelleğini tamamen temizler (pull-to-refresh için kullanılabilir).
  void clearSearchCache() {
    _searchCache.clear();
    _relatedCache.clear();
  }

  Future<Track> trackById(String id) async {
    try {
      final video = await _yt.videos.get(id).timeout(_requestTimeout);
      return _fromVideo(video);
    } catch (_) {
      // Invidious video detayını dene.
    }

    final data = await _invGet('/api/v1/videos/${Uri.encodeComponent(id)}');
    if (data is Map) {
      final track = _trackFromInv(data);
      if (track != null) return track;
    }

    // Son çare: oEmbed yalnızca başlık/sanatçı/kapak verir.
    try {
      final watch = 'https://www.youtube.com/watch?v=$id';
      final response = await http
          .get(
            Uri.parse(
              'https://www.youtube.com/oembed'
              '?url=${Uri.encodeQueryComponent(watch)}&format=json',
            ),
          )
          .timeout(_requestTimeout);
      if (response.statusCode == 200) {
        final oembed = jsonDecode(response.body);
        if (oembed is Map) {
          final title = oembed['title']?.toString().trim() ?? '';
          if (title.isNotEmpty) {
            final author = oembed['author_name']?.toString().trim() ?? '';
            final thumb = oembed['thumbnail_url']?.toString() ?? '';
            return Track(
              id: id,
              title: title,
              artist: author.isEmpty ? 'Bilinmeyen' : author,
              coverUrl: thumb.isEmpty ? null : thumb,
            );
          }
        }
      }
    } catch (_) {}

    throw StateError(
        'Video bilgisine ulaşılamadı. Bağlantınızı kontrol edip tekrar deneyin.');
  }

  Future<void> _collectPlaylistVideos(
    String id,
    List<Track> tracks,
    int limit,
  ) async {
    await for (final video in _yt.playlists.getVideos(id)) {
      final track = _fromVideo(video);
      if (track.id.isEmpty || track.title.trim().isEmpty) continue;
      tracks.add(track);
      if (tracks.length >= limit) break;
    }
  }

  Future<List<Track>> playlist(
    String id, {
    int limit = 200,
    String? seed,
  }) async {
    final tracks = <Track>[];
    try {
      await _collectPlaylistVideos(id, tracks, limit).timeout(_playlistTimeout);
    } catch (_) {
      // Mix/Radyo listelerinde video kimliği yedek kaynak olur.
    }

    if (tracks.isEmpty) {
      final data = await _invGet(
        '/api/v1/playlists/${Uri.encodeComponent(id)}',
      );
      if (data is Map && data['videos'] is List) {
        for (final item in data['videos'] as List) {
          if (item is! Map) continue;
          final track = _trackFromInv(item);
          if (track == null || track.id.isEmpty || track.title.trim().isEmpty) {
            continue;
          }
          tracks.add(track);
          if (tracks.length >= limit) break;
        }
      }
    }

    if (tracks.isEmpty) {
      tracks.addAll(await _playlistFromInnerTube(id, limit: limit));
    }

    if (tracks.isEmpty && seed != null) {
      return related(seed, limit: limit);
    }
    return tracks;
  }

  Future<PlaylistInfo?> playlistInfo(String id) async {
    try {
      final info = await _yt.playlists.get(id).timeout(_requestTimeout);
      return PlaylistInfo(
        id: info.id.value,
        title: info.title,
        author: info.author,
      );
    } catch (_) {
      // Invidious liste detayına geç.
    }

    final data = await _invGet(
      '/api/v1/playlists/${Uri.encodeComponent(id)}',
    );
    if (data is Map) {
      final title = data['title']?.toString().trim() ?? '';
      if (title.isNotEmpty) {
        final author = data['author']?.toString().trim() ?? '';
        final rawThumb =
            data['thumbnailUrl'] ?? data['thumbnail'] ?? data['image'];
        String? thumb;
        if (rawThumb is String && rawThumb.isNotEmpty) {
          thumb = rawThumb;
        } else if (rawThumb is Map) {
          thumb = rawThumb['url']?.toString();
        } else if (data['videoThumbnails'] is List) {
          for (final item in data['videoThumbnails'] as List) {
            if (item is Map && item['url']?.toString().isNotEmpty == true) {
              thumb = item['url']?.toString();
              break;
            }
          }
        }
        return PlaylistInfo(
          id: data['playlistId']?.toString() ?? id,
          title: title,
          author: author.isEmpty ? 'Bilinmeyen' : author,
          thumbUrl: thumb,
        );
      }
    }

    return _playlistInfoFromInnerTube(id);
  }

  String _playlistBrowseId(String id) {
    final trimmed = id.trim();
    if (trimmed.isEmpty) return trimmed;
    if (trimmed.startsWith('VL')) return trimmed;
    return 'VL$trimmed';
  }

  Future<List<Track>> _playlistFromInnerTube(
    String id, {
    required int limit,
  }) async {
    final browseId = _playlistBrowseId(id);
    if (browseId.isEmpty) return const <Track>[];

    for (final spec in _clients) {
      try {
        final tracks = <Track>[];
        final seen = <String>{};
        String? continuation;
        var pages = 0;
        while (tracks.length < limit && pages < 5) {
          pages++;
          final body = continuation == null
              ? jsonEncode({
                  'context': {'client': spec['client']},
                  'browseId': browseId,
                })
              : jsonEncode({
                  'context': {'client': spec['client']},
                  'continuation': continuation,
                });
          final response = await _innerTubePost(
            Uri.parse(
              'https://www.youtube.com/youtubei/v1/browse'
              '?key=${spec['key']}&prettyPrint=false',
            ),
            headers: {
              'content-type': 'application/json',
              'accept-language': 'en-US,en;q=0.9',
              'x-youtube-client-name': '${spec['name']}',
              'x-youtube-client-version': '${spec['version']}',
              'user-agent': '${spec['ua']}',
            },
            body: body,
          );
          if (response.statusCode != 200) break;
          final data = jsonDecode(response.body);
          if (data is! Map) break;
          final next = _collectPlaylistTracksFromBrowse(
            data,
            tracks,
            seen,
            limit,
          );
          if (tracks.isEmpty && next == null) break;
          continuation = next;
          if (continuation == null || continuation.isEmpty) break;
        }
        if (tracks.isNotEmpty) return tracks;
      } catch (_) {
        continue;
      }
    }
    return const <Track>[];
  }

  String? _collectPlaylistTracksFromBrowse(
    Map data,
    List<Track> out,
    Set<String> seen,
    int limit,
  ) {
    String? continuation;
    final renderers = <Map>[];
    _findPlaylistVideoRenderers(data, renderers);
    for (final renderer in renderers) {
      if (out.length >= limit) break;
      final track = _trackFromPlaylistRenderer(renderer);
      if (track == null) continue;
      if (seen.add(track.id)) out.add(track);
    }
    continuation = _findContinuationToken(data);
    return continuation;
  }

  void _findPlaylistVideoRenderers(Object? node, List<Map> out) {
    if (node is List) {
      for (final item in node) {
        _findPlaylistVideoRenderers(item, out);
      }
      return;
    }
    if (node is! Map) return;
    final renderer = node['playlistVideoRenderer'];
    if (renderer is Map) {
      out.add(renderer);
    }
    final compact = node['playlistPanelVideoRenderer'];
    if (compact is Map) {
      out.add(compact);
    }
    final music = node['musicResponsiveListItemRenderer'];
    if (music is Map) {
      out.add(music);
    }
    for (final value in node.values) {
      _findPlaylistVideoRenderers(value, out);
    }
  }

  String? _findContinuationToken(Object? node) {
    if (node is List) {
      for (final item in node) {
        final found = _findContinuationToken(item);
        if (found != null) return found;
      }
      return null;
    }
    if (node is! Map) return null;
    final continuationCommand = node['continuationCommand'];
    if (continuationCommand is Map) {
      final token = continuationCommand['token']?.toString().trim();
      if (token != null && token.isNotEmpty) return token;
    }
    final nextContinuationData = node['nextContinuationData'];
    if (nextContinuationData is Map) {
      final token = nextContinuationData['continuation']?.toString().trim();
      if (token != null && token.isNotEmpty) return token;
    }
    for (final value in node.values) {
      final found = _findContinuationToken(value);
      if (found != null) return found;
    }
    return null;
  }

  Track? _trackFromPlaylistRenderer(Map renderer) {
    // musicResponsiveListItemRenderer (YouTube Music)
    if (renderer['flexColumns'] is List || renderer['playlistItemData'] is Map) {
      return _trackFromMusicPlaylistRenderer(renderer);
    }

    final id = renderer['videoId']?.toString().trim() ?? '';
    final title = _textOf(renderer['title']);
    if (id.isEmpty || title.isEmpty) return null;

    final author = _textOf(renderer['shortBylineText']).isNotEmpty
        ? _textOf(renderer['shortBylineText'])
        : _textOf(renderer['longBylineText']);
    final lengthText = _textOf(renderer['lengthText']);
    final lengthSecondsRaw = renderer['lengthSeconds']?.toString();
    Duration? duration;
    final seconds = int.tryParse(lengthSecondsRaw ?? '');
    if (seconds != null && seconds > 0) {
      duration = Duration(seconds: seconds);
    } else if (lengthText.isNotEmpty) {
      duration = _parseDurationText(lengthText);
    }

    String? coverUrl;
    final thumbs = renderer['thumbnail']?['thumbnails'];
    if (thumbs is List && thumbs.isNotEmpty) {
      final last = thumbs.last;
      if (last is Map) {
        final url = last['url']?.toString().trim();
        if (url != null && url.isNotEmpty) coverUrl = url;
      }
    }

    String? artistId;
    final runs = renderer['shortBylineText'] is Map
        ? (renderer['shortBylineText']['runs'] as List?)
        : null;
    if (runs != null) {
      for (final run in runs.whereType<Map>()) {
        final browseId = run['navigationEndpoint']?['browseEndpoint']
                ?['browseId']
            ?.toString();
        if (browseId != null && browseId.startsWith('UC')) {
          artistId = browseId;
          break;
        }
      }
    }

    return Track(
      id: id,
      title: title,
      artist: author.isEmpty ? 'Bilinmeyen' : author,
      duration: duration,
      artistId: artistId,
      coverUrl: coverUrl,
    );
  }

  Track? _trackFromMusicPlaylistRenderer(Map renderer) {
    final id = renderer['playlistItemData']?['videoId']?.toString().trim() ??
        renderer['videoId']?.toString().trim() ??
        '';
    if (id.isEmpty) return null;

    String textFromFlex(int index) {
      final cols = renderer['flexColumns'];
      if (cols is! List || index >= cols.length) return '';
      final col = cols[index];
      if (col is! Map) return '';
      final text = col['musicResponsiveListItemFlexColumnRenderer']?['text'];
      return _textOf(text);
    }

    final title = textFromFlex(0);
    if (title.isEmpty) return null;
    final author = textFromFlex(1);

    Duration? duration;
    final fixedCols = renderer['fixedColumns'];
    if (fixedCols is List) {
      for (final col in fixedCols.whereType<Map>()) {
        final text = col['musicResponsiveListItemFixedColumnRenderer']?['text'];
        final d = _parseDurationText(_textOf(text));
        if (d != null) {
          duration = d;
          break;
        }
      }
    }
    duration ??= _parseDurationText(textFromFlex(2));

    String? coverUrl;
    final thumbs = renderer['thumbnail']?['musicThumbnailRenderer']
        ?['thumbnail']?['thumbnails'];
    if (thumbs is List && thumbs.isNotEmpty) {
      final last = thumbs.last;
      if (last is Map) {
        final url = last['url']?.toString().trim();
        if (url != null && url.isNotEmpty) coverUrl = url;
      }
    }

    String? artistId;
    final cols = renderer['flexColumns'];
    if (cols is List && cols.length > 1) {
      final col = cols[1];
      if (col is Map) {
        final runs = col['musicResponsiveListItemFlexColumnRenderer']?['text']
            ?['runs'];
        if (runs is List) {
          for (final run in runs.whereType<Map>()) {
            final browseId = run['navigationEndpoint']?['browseEndpoint']
                    ?['browseId']
                ?.toString();
            if (browseId != null && browseId.startsWith('UC')) {
              artistId = browseId;
              break;
            }
          }
        }
      }
    }

    return Track(
      id: id,
      title: title,
      artist: author.isEmpty ? 'Bilinmeyen' : author,
      duration: duration,
      artistId: artistId,
      coverUrl: coverUrl,
    );
  }

  Duration? _parseDurationText(String text) {
    final parts = text
        .trim()
        .split(':')
        .map((p) => int.tryParse(p.trim()))
        .toList();
    if (parts.isEmpty || parts.any((p) => p == null)) return null;
    final values = parts.cast<int>();
    if (values.length == 3) {
      return Duration(hours: values[0], minutes: values[1], seconds: values[2]);
    }
    if (values.length == 2) {
      return Duration(minutes: values[0], seconds: values[1]);
    }
    if (values.length == 1) {
      return Duration(seconds: values[0]);
    }
    return null;
  }

  Future<PlaylistInfo?> _playlistInfoFromInnerTube(String id) async {
    final browseId = _playlistBrowseId(id);
    if (browseId.isEmpty) return null;
    for (final spec in _clients) {
      try {
        final response = await _innerTubePost(
          Uri.parse(
            'https://www.youtube.com/youtubei/v1/browse'
            '?key=${spec['key']}&prettyPrint=false',
          ),
          headers: {
            'content-type': 'application/json',
            'accept-language': 'en-US,en;q=0.9',
            'x-youtube-client-name': '${spec['name']}',
            'x-youtube-client-version': '${spec['version']}',
            'user-agent': '${spec['ua']}',
          },
          body: jsonEncode({
            'context': {'client': spec['client']},
            'browseId': browseId,
          }),
        );
        if (response.statusCode != 200) continue;
        final data = jsonDecode(response.body);
        if (data is! Map) continue;
        final info = _playlistInfoFromBrowse(data, id);
        if (info != null) return info;
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  PlaylistInfo? _playlistInfoFromBrowse(Map data, String fallbackId) {
    final header = data['header'];
    String title = '';
    String author = '';
    String? thumb;

    if (header is Map) {
      final pageHeader = header['pageHeaderRenderer'];
      final playlistHeader = header['playlistHeaderRenderer'];
      if (playlistHeader is Map) {
        title = _textOf(playlistHeader['title']);
        author = _textOf(playlistHeader['ownerText']);
        final thumbList = playlistHeader['playlistHeaderBanner']
            ?['heroPlaylistThumbnailRenderer']?['thumbnail']?['thumbnails'];
        if (thumbList is List && thumbList.isNotEmpty) {
          final last = thumbList.last;
          if (last is Map) thumb = last['url']?.toString();
        }
      } else if (pageHeader is Map) {
        title = _textOf(pageHeader['pageTitle']);
        final content = pageHeader['content'];
        if (content is Map) {
          final desc = content['pageHeaderViewModel']?['description']
              ?['descriptionPreviewViewModel']?['description']
              ?['content'];
          if (author.isEmpty && desc is String) {
            // best effort; author often elsewhere
          }
        }
      }
    }

    if (title.isEmpty) {
      final micro = data['microformat']?['microformatDataRenderer'];
      if (micro is Map) {
        title = micro['title']?.toString().trim() ?? '';
        thumb ??= (micro['thumbnail']?['thumbnails'] is List &&
                (micro['thumbnail']['thumbnails'] as List).isNotEmpty)
            ? ((micro['thumbnail']['thumbnails'] as List).last
                as Map)['url']
                ?.toString()
            : null;
      }
    }

    if (title.isEmpty) return null;
    return PlaylistInfo(
      id: fallbackId,
      title: title,
      author: author.isEmpty ? 'Bilinmeyen' : author,
      thumbUrl: thumb,
    );
  }

  /// İlgili videolar: youtube_explode, InnerTube `next`, birden fazla
  /// Invidious örneği ve son başarılı sonuçlar sırasıyla denenir.
  /// Hiçbir kaynak yanıt vermezse istisna fırlatmaz, boş liste döner.
  Future<List<Track>> related(String videoId, {int limit = 30}) async {
    if (videoId.isEmpty || limit <= 0) return const <Track>[];

    try {
      final collected = <Track>[];
      final seen = <String>{};

      void addAll(Iterable<Track> items) {
        for (final track in items) {
          if (track.id.isEmpty || track.title.isEmpty) continue;
          if (seen.add(track.id)) collected.add(track);
        }
      }

      // 1) youtube_explode önerileri.
      try {
        final video = await _yt.videos.get(videoId).timeout(_requestTimeout);
        final related =
            await _yt.videos.getRelatedVideos(video).timeout(_requestTimeout);
        if (related != null) addAll(related.map(_fromVideo));
      } catch (_) {}

      // 2) InnerTube `next` yanıtı.
      addAll(await _relatedFromInnerTube(videoId, limit: limit));

      // 3) Her Invidious örneği ayrı ayrı denenir.
      addAll(await _invRecommended(videoId, limit));

      // 4) Önceki sonuçlar yalnızca tüm canlı kaynaklar boşsa kullanılır.
      if (collected.isEmpty) {
        addAll(_relatedCache[videoId] ?? const <Track>[]);
      }
      if (collected.isEmpty) return const <Track>[];

      _relatedCache[videoId] =
          List<Track>.unmodifiable(collected.take(_maxSearchResults));
      if (_relatedCache.length > _maxSearchEntries) {
        _relatedCache.remove(_relatedCache.keys.first);
      }

      // Oturum başına 50 parça sınırı radyoyu susturuyordu. Tekrar eden
      // parçaları çalar kendi kuyruğunda zaten ayıklıyor; burada tüm sonuçlar
      // döndürülür, böylece her yeni tohum parça kuyruğu büyütmeye devam eder.
      return collected.take(limit).toList();
    } catch (_) {
      return const <Track>[];
    }
  }

  Future<List<Track>> _relatedFromInnerTube(
    String videoId, {
    required int limit,
  }) async {
    for (final spec in _clients) {
      try {
        final response = await _innerTubePost(
          Uri.parse(
            'https://www.youtube.com/youtubei/v1/next'
            '?key=${spec['key']}&prettyPrint=false',
          ),
          headers: {
            'content-type': 'application/json',
            'accept-language': 'en-US,en;q=0.9',
            'x-youtube-client-name': spec['name'],
            'x-youtube-client-version': spec['version'],
            'user-agent': spec['ua'],
          },
          body: jsonEncode({
            'context': {'client': spec['client']},
            'videoId': videoId,
          }),
        );
        if (response.statusCode != 200) continue;
        final data = jsonDecode(response.body);
        if (data is! Map) continue;
        final found = <Track>[];
        _collectVideoRenderers(data, found, limit);
        if (found.isNotEmpty) return found;
      } catch (_) {
        continue;
      }
    }
    return const <Track>[];
  }

  /// InnerTube `next` ağacındaki video/compactVideo/gridVideo renderer'larını
  /// derinlemesine toplar.
  void _collectVideoRenderers(
    Object? node,
    List<Track> out,
    int limit,
  ) {
    if (out.length >= limit) return;
    if (node is List) {
      for (final item in node) {
        if (out.length >= limit) return;
        _collectVideoRenderers(item, out, limit);
      }
      return;
    }
    if (node is! Map) return;

    final renderer = node['videoRenderer'] ??
        node['compactVideoRenderer'] ??
        node['gridVideoRenderer'];
    if (renderer is Map) {
      final id = renderer['videoId']?.toString() ?? '';
      final title = _textOf(renderer['title']);
      if (id.isNotEmpty && title.isNotEmpty) {
        final author = _textOf(renderer['ownerText']);
        out.add(Track(
          id: id,
          title: title,
          artist: author.isEmpty ? 'Bilinmeyen' : author,
        ));
      }
    }

    for (final value in node.values) {
      if (out.length >= limit) return;
      _collectVideoRenderers(value, out, limit);
    }
  }

  static String _textOf(Object? node) {
    if (node is String) return node.trim();
    if (node is! Map) return '';
    final simple = node['simpleText']?.toString().trim() ?? '';
    if (simple.isNotEmpty) return simple;
    final runs = node['runs'];
    if (runs is List) {
      return runs
          .map((run) => run is Map ? (run['text']?.toString() ?? '') : '')
          .join()
          .trim();
    }
    return '';
  }

  Future<List<Track>> _invRecommended(String videoId, int limit) async {
    final out = <Track>[];
    final seen = <String>{};
    final path = '/api/v1/videos/${Uri.encodeComponent(videoId)}';
    for (final base in _activeInvBases) {
      if (out.length >= limit) break;
      try {
        final response =
            await http.get(Uri.parse('$base$path')).timeout(_invTimeout);
        if (response.statusCode != 200) continue;
        final data = jsonDecode(response.body);
        if (data is! Map) continue;
        final recommendations = data['recommendedVideos'];
        if (recommendations is! List) continue;
        for (final item in recommendations.whereType<Map>()) {
          final track = _trackFromInv(item);
          if (track == null || track.id.isEmpty) continue;
          if (seen.add(track.id)) out.add(track);
          if (out.length >= limit) break;
        }
      } catch (_) {
        continue;
      }
    }
    return out;
  }

  Future<void> _collectUploads(
    String channelId,
    List<Track> tracks,
    int limit,
  ) async {
    await for (final video in _yt.channels.getUploads(ChannelId(channelId))) {
      tracks.add(_fromVideo(video));
      if (tracks.length >= limit) break;
    }
  }

  /// Eski imza korunur; metadata'lı yeni API [artistPlaylist].
  Future<List<Track>> artistTracks(
    String name, {
    String? channelId,
    int limit = 60,
    bool refresh = false,
  }) async {
    if (channelId != null && channelId.isNotEmpty) {
      try {
        final tracks = <Track>[];
        await _collectUploads(channelId, tracks, limit)
            .timeout(_playlistTimeout);
        if (tracks.isNotEmpty) return tracks;
      } catch (_) {}
    }
    return search('$name en iyi şarkılar', limit: limit, refresh: refresh);
  }

  /// Sanatçı şarkılarını, UI'da ayrı çalma listesi olarak gösterilebilecek
  /// [PlaylistInfo] metadata'sıyla birlikte döner.
  Future<ArtistPlaylist> artistPlaylist(
    String channelId, {
    String? name,
    String? query,
  }) async {
    final id = channelId.trim();
    final cleanName = name?.trim() ?? '';
    final cleanQuery = query?.trim() ?? '';
    final title = cleanName.isNotEmpty
        ? cleanName
        : (cleanQuery.isNotEmpty ? cleanQuery : 'Sanatçı çalma listesi');
    List<Track> tracks = const <Track>[];
    if (id.isNotEmpty) {
      tracks = await artistTracks(title, channelId: id, limit: 60);
    }
    if (tracks.isEmpty && cleanQuery.isNotEmpty) {
      tracks = await search(cleanQuery, limit: 60);
    }
    final info = PlaylistInfo(
      id: id.isEmpty ? (cleanQuery.isNotEmpty ? cleanQuery : title) : id,
      title: title,
      author: title,
      thumbUrl: tracks.isEmpty ? null : tracks.first.thumb,
    );
    return ArtistPlaylist(
      info: info,
      tracks: List<Track>.unmodifiable(tracks),
    );
  }

  Uri? _cached(String id) {
    final uri = _cache[id];
    final at = _cachedAt[id];
    if (uri == null || at == null) return null;
    if (DateTime.now().difference(at) > _cacheTtl) {
      _dropUri(id);
      return null;
    }
    return uri;
  }

  void dropUri(String id) => _dropUri(id);

  void _dropUri(String id) {
    _cache.remove(id);
    _cachedAt.remove(id);
    _uriCheckedAt.remove(id);
  }

  void _remember(String id, Uri uri) {
    _cache[id] = uri;
    _cachedAt[id] = DateTime.now();
    _uriCheckedAt[id] = DateTime.now();
  }

  /// İmzalı URI'nin hâlâ geçerli olup olmadığını kontrol eder.
  ///
  /// YouTube imzalı googlevideo adresleri HEAD isteğine sık sık 403 döndürür;
  /// bu yüzden doğrulamayı atlarız, TTL zaten yeniden çözümü garanti eder.
  /// Diğer hostlarda 1 baytlık Range-GET, HEAD'den daha güvenilirdir.
  Future<bool> _isUriUsable(Uri uri) async {
    // Googlevideo imzalı URL'ler HEAD/Range GET'e sık 403 döndürür; TTL yeterli.
    if (uri.host.endsWith('googlevideo.com')) return true;
    try {
      final headers = <String, String>{'Range': 'bytes=0-0'};
      if (uri.host.endsWith('youtube.com')) {
        headers['User-Agent'] =
            'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Mobile Safari/537.36';
        headers['Referer'] = 'https://www.youtube.com/';
        headers['Origin'] = 'https://www.youtube.com';
      }
      final response = await http.get(uri, headers: headers).timeout(_requestTimeout);
      return !_staleUriStatuses.contains(response.statusCode);
    } catch (_) {
      return true;
    }
  }

  /// Tüm önbelleği temizler: çözülmüş ses adresleri, arama ve ilgili-parça
  /// sonuçları. Kullanıcı "önbelleği temizle" ya da kalite değiştirince
  /// bayat sonuçlar kalmaması için hepsi sıfırlanır.
  void clearCache() {
    _cache.clear();
    _cachedAt.clear();
    _uriCheckedAt.clear();
    _resolving.clear();
    _resolvingPriority.clear();
    _playability.clear();
    _playabilityStatuses.clear();
    _resolveDebug.clear();
    clearSearchCache();
  }

  /// Cold-start: visitorData and basic client state warmed up so first play
  /// resolve is less likely to hit cold network/InnerTube edge cases.
  Future<void> warmup() async {
    try {
      await _visitorDataFor('jNQXAC9IVRw').timeout(const Duration(seconds: 3));
    } catch (_) {}
  }

  /// Arka plandaki prefetch ile kullanıcı dokunması aynı çözümü paylaşır.
  /// Arka plan çözümü semaphore kuyruğundaysa kullanıcı dokunuşu ona bağlanmaz;
  /// ayrı, öncelikli bir çözüm başlatılır.
  Future<Uri> uriFor(String id, {bool priority = false}) {
    final running = _resolving[id];
    if (running != null &&
        !shouldBypassRunningResolve(
          priority: priority,
          hasRunning: true,
          runningIsPriority: _resolvingPriority[id] ?? false,
        )) {
      return running;
    }
    late final Future<Uri> future;
    future = audioUri(id, priority: priority).whenComplete(() {
      if (identical(_resolving[id], future)) {
        _resolving.remove(id);
        _resolvingPriority.remove(id);
      }
    });
    _resolving[id] = future;
    _resolvingPriority[id] = priority;
    return future;
  }

  /// Zaman aşımına uğrayan çözümün bookkeeping kaydını kaldırır. Ağ isteği
  /// iptal edilemez; yalnızca sonraki dokunuşun bayat future'a bağlanması
  /// engellenir. [future] kimliği eşleşmezse daha yeni bir çözüm korunur.
  void dropResolve(String id, Future<Uri> future) {
    if (identical(_resolving[id], future)) {
      _resolving.remove(id);
      _resolvingPriority.remove(id);
    }
  }

  /// Sonraki parçanın adresini arka planda ısıtır.
  Future<void> prefetch(String id) async {
    if (id.isEmpty || _cached(id) != null) return;
    try {
      await uriFor(id);
    } catch (_) {
      // Sessiz: kullanıcıya bağlantı bilgisi gösterilmez.
    }
  }

  /// Görünen arama/ liste satırlarını sınırlı sayıda ısıtır.
  Future<void> prefetchVisible(Iterable<String> ids) async {
    final targets = <String>{};
    for (final id in ids) {
      if (id.isEmpty || _cached(id) != null) continue;
      targets.add(id);
    }
    final limit = prefetchLimit(mobileData: mobileData);
    final selected = targets.take(limit).toList(growable: false);
    if (selected.isEmpty) return;
    await Future.wait(
      selected.map(prefetch),
      eagerError: false,
    );
  }

  /// Çözülmüş akış adresi. Önbellekte varsa doğrulayıp kullanır,
  /// bayatsa (403/410/404) anında invalide edip yeniden çözer.
  Future<Uri> audioUri(String id, {bool priority = false}) async {
    final cached = _cached(id);
    if (cached != null) {
      final checked = _uriCheckedAt[id];
      final needsCheck = checked == null ||
          DateTime.now().difference(checked) > _uriValidationTtl;
      if (!needsCheck) return cached;
      if (priority) {
        // Kullanıcı dokunuşu 6 sn'ye kadar sürebilen Range-GET kontrolünde
        // bekletilmez. Doğrulama arka planda sürer; URI bayatsa düşürülür.
        _uriCheckedAt[id] = DateTime.now();
        unawaited(() async {
          if (!await _isUriUsable(cached) && identical(_cache[id], cached)) {
            _dropUri(id);
          }
        }());
        return cached;
      }
      if (await _isUriUsable(cached)) {
        _uriCheckedAt[id] = DateTime.now();
        return cached;
      }
      _dropUri(id);
    }
    return _resolve(id, priority: priority);
  }

  /// Eski çağrılar için uyumluluk takma adı.
  Future<Uri> fastUri(String id, {bool priority = false}) =>
      audioUri(id, priority: priority);

  /// Önbelleği atlayıp doğrudan çözümü farklı yollarla yeniden dener.
  Future<Uri?> forceDirect(String id) async {
    if (id.isEmpty) return null;
    _dropUri(id);
    _playability.remove(id);

    // 1) Tüm InnerTube istemcileri + Invidious ile taze çözüm.
    try {
      final uri = await _resolve(id).timeout(_resolveTimeout);
      if (await _isUriUsable(uri)) {
        _remember(id, uri);
        return uri;
      }
      _dropUri(id);
    } catch (_) {}

    // 2) Playability durumu sıfırlanmış ikinci geçiş.
    _playability.remove(id);
    try {
      final uri = await innerTube(id).timeout(_resolveTimeout);
      if (uri != null && await _isUriUsable(uri)) {
        _remember(id, uri);
        return uri;
      }
    } catch (_) {}

    // 3) youtube_explode manifest yedeği (kaliteye göre itag seçimi).
    try {
      final manifest = await _yt.videos.streamsClient
          .getManifest(id)
          .timeout(_resolveTimeout);
      final streams = manifest.audioOnly.toList();
      final playable =
          streams.where(_windowsPlayableStream).toList(growable: false);
      final itags = _specFor(quality).itags;
      for (final itag in itags) {
        for (final stream in playable) {
          if (stream.tag != itag) continue;
          if (await _isUriUsable(stream.url)) {
            _remember(id, stream.url);
            return stream.url;
          }
        }
      }
      playable.sort((a, b) => quality == 'low'
          ? a.bitrate.compareTo(b.bitrate)
          : b.bitrate.compareTo(a.bitrate));
      for (final stream in playable) {
        if (await _isUriUsable(stream.url)) {
          _remember(id, stream.url);
          return stream.url;
        }
      }
    } catch (_) {}

    return null;
  }

  Future<Uri> _resolve(String id, {bool priority = false}) async {
    final uri = await innerTube(id, priority: priority);
    if (uri != null) {
      _remember(id, uri);
      return uri;
    }
    final dbg = (_resolveDebug[id] ?? '').trim();
    final status = _playability[id];
    if (status != null && status.isNotEmpty && status != 'OK') {
      final reason = dbg.isEmpty ? status : '$status [$dbg]';
      throw AudioBlocked(id, reason);
    }
    final detail = dbg.isEmpty ? '' : ' [$dbg]';
    throw StateError(
        'Ses akışına ulaşılamadı. Bağlantınızı kontrol edip tekrar deneyin.$detail');
  }

  Future<http.Response> _innerTubePost(
    Uri url, {
    required Map<String, String> headers,
    required String body,
  }) =>
      http.post(url, headers: headers, body: body).timeout(_requestTimeout);

  Future<void> _acquireResolveSlot() async {
    if (_resolveSlots > 0) {
      _resolveSlots--;
      return;
    }
    final waiter = Completer<void>();
    _resolveWaiters.add(waiter);
    await waiter.future;
  }

  void _releaseResolveSlot() {
    if (_resolveWaiters.isNotEmpty) {
      _resolveWaiters.removeAt(0).complete();
    } else {
      _resolveSlots++;
    }
  }

  /// Doğrudan InnerTube isteğiyle oynatılabilir ses adresini bulur.
  /// InnerTube istemcileri, Invidious ve youtube_explode manifest paralel
  /// yarışır; ilk geçerli URI kazanır.
  Future<Uri?> innerTube(String id, {bool priority = false}) async {
    if (!priority) await _acquireResolveSlot();
    try {
      return await _innerTubeUnlocked(id);
    } finally {
      if (!priority) _releaseResolveSlot();
    }
  }

  Future<Uri?> _innerTubeUnlocked(String id) async {
    final quality = this.quality;
    final spec = _specFor(quality);

    _playability.remove(id);
    _playabilityStatuses.remove(id);
    _resolveDebug[id] = '';

    String? visitor;
    try {
      visitor = await _visitorDataFor(id).timeout(const Duration(milliseconds: 600));
    } catch (_) {}
    final uri = await firstSuccess<Uri>([
      for (final client in _clients)
        _innerTubeClient(client, id, spec, visitor: visitor),
      _invidiousAudioUri(id, spec),
      _pipedAudioUri(id, spec),
      _youtubeExplodeUri(id, spec),
    ]);
    if (uri != null) return uri;

    final statuses = _playabilityStatuses[id] ?? const <String>{};
    final dbg = (_resolveDebug[id] ?? '').trim();
    if (statuses.isNotEmpty) {
      const hardBlocked = {'LOGIN_REQUIRED', 'UNPLAYABLE', 'CONTENT_CHECK_REQUIRED', 'AGE_CHECK_REQUIRED', 'AGE_VERIFICATION_REQUIRED'};
      final allBlocked = statuses.every((s) => hardBlocked.contains(s) || s == 'ERROR');
      if (allBlocked) _playability[id] = statuses.first;
    }
    if (dbg.isNotEmpty) {
      _playabilityStatuses[id] = {...statuses, 'DBG:$dbg'};
    }
    return null;
  }

  Future<Uri?> _invidiousAudioUri(String id, _QualitySpec spec) async {
    try {
      final inv = await _invGet(
        '/api/v1/videos/${Uri.encodeComponent(id)}?local=true',
      ).timeout(const Duration(seconds: 12));
      if (inv is! Map) return null;
      final formats = <Map>[
        ...(inv['formatStreams'] as List? ?? const []).whereType<Map>(),
        ...(inv['adaptiveFormats'] as List? ?? const []).whereType<Map>(),
      ];
      return await _pickAudioUri(formats, spec);
    } catch (e) {
      _resolveDebug[id] = '${_resolveDebug[id] ?? ''}inv:err ';
      return null;
    }
  }

  Future<Uri?> _pipedAudioUri(String id, _QualitySpec spec) async {
    return firstSuccess<Uri>([
      for (final base in _pipedBases) _pipedAudioUriBase(base, id, spec),
    ]);
  }

  Future<Uri?> _pipedAudioUriBase(
      String base, String id, _QualitySpec spec) async {
    try {
      final response = await http
          .get(Uri.parse('$base/streams/${Uri.encodeComponent(id)}'))
          .timeout(const Duration(seconds: 8));
      if (response.statusCode != 200) {
        _resolveDebug[id] = '${_resolveDebug[id] ?? ''}piped:${response.statusCode} ';
        return null;
      }
      final data = jsonDecode(response.body);
      if (data is! Map) return null;
      final streams = <Map>[
        ...(data['audioStreams'] as List? ?? const []).whereType<Map>(),
      ];
      if (streams.isEmpty) {
        _resolveDebug[id] = '${_resolveDebug[id] ?? ''}piped:empty ';
        return null;
      }

      bool isPlayablePiped(Map s) {
        final mime = (s['mimeType'] ?? '').toString().toLowerCase();
        if (_isWindows && (mime.contains('webm') || mime.contains('opus'))) {
          return false;
        }
        return true;
      }

      final candidates = streams.where(isPlayablePiped).toList();
      final usable = candidates.isEmpty ? streams : candidates;

      int bitrateOf(Map s) {
        final v = s['bitrate'];
        if (v is num) return v.toInt();
        return int.tryParse(v?.toString() ?? '') ?? 0;
      }

      int? itagOf(Map s) {
        final v = s['itag'];
        if (v is num) return v.toInt();
        return int.tryParse(v?.toString() ?? '');
      }

      Uri? uriOf(Map s) {
        final url = s['url']?.toString() ?? '';
        if (url.isEmpty) return null;
        return Uri.tryParse(url);
      }

      for (final itag in spec.itags) {
        for (final s in usable) {
          if (itagOf(s) != itag) continue;
          final uri = uriOf(s);
          if (uri != null && await _isUriUsable(uri)) return uri;
        }
      }
      usable.sort((a, b) => spec.preferHighestBitrate
          ? bitrateOf(b).compareTo(bitrateOf(a))
          : bitrateOf(a).compareTo(bitrateOf(b)));
      for (final s in usable) {
        final uri = uriOf(s);
        if (uri != null && await _isUriUsable(uri)) return uri;
      }
    } catch (e) {
      _resolveDebug[id] = '${_resolveDebug[id] ?? ''}piped:err ';
    }
    return null;
  }

  Future<Uri?> _youtubeExplodeUri(String id, _QualitySpec spec) async {
    try {
      final manifest = await _yt.videos.streamsClient
          .getManifest(id)
          .timeout(_resolveTimeout);
      final audio = manifest.audioOnly.toList();
      final muxed = manifest.muxed.toList();
      final audioPlayable = audio.where(_windowsPlayableStream).toList(growable: false);
      final muxedPlayable = muxed.where(_windowsPlayableStream).toList(growable: false);
      final candidates = <dynamic>[
        ...(audioPlayable.isEmpty ? audio : audioPlayable),
        ...(muxedPlayable.isEmpty ? muxed : muxedPlayable),
      ];
      for (final itag in spec.itags) {
        for (final stream in candidates) {
          if (stream.tag != itag) continue;
          if (await _isUriUsable(stream.url)) return stream.url;
        }
      }
      candidates.sort((a, b) => spec.preferHighestBitrate
          ? b.bitrate.compareTo(a.bitrate)
          : a.bitrate.compareTo(b.bitrate));
      for (final stream in candidates) {
        if (await _isUriUsable(stream.url)) return stream.url;
      }
    } catch (e) {
      _resolveDebug[id] = '${_resolveDebug[id] ?? ''}ytExplode:err ';
    }
    return null;
  }

  Future<String?> _visitorDataFor(String id) {
    final cached = _visitorData;
    final at = _visitorDataAt;
    if (cached != null &&
        cached.isNotEmpty &&
        at != null &&
        DateTime.now().difference(at) < _visitorTtl) {
      return Future<String?>.value(cached);
    }
    final running = _visitorFuture;
    if (running != null) return running;
    late final Future<String?> future;
    future = _fetchVisitorData(id).whenComplete(() {
      if (identical(_visitorFuture, future)) _visitorFuture = null;
    });
    _visitorFuture = future;
    return future;
  }

  Future<String?> _fetchVisitorData(String id) async {
    try {
      final response = await _innerTubePost(
        Uri.parse(
          'https://www.youtube-nocookie.com/youtubei/v1/player'
          '?key=${_visionosClient['key']}&prettyPrint=false',
        ),
        headers: _playerHeaders(_visionosClient),
        body: _playerBody(id, _visionosClient, null),
      );
      if (response.statusCode != 200) return null;
      final data = jsonDecode(response.body);
      if (data is! Map) return null;
      final value = _visitorFrom(data);
      if (value != null) {
        _visitorData = value;
        _visitorDataAt = DateTime.now();
      }
      return value;
    } catch (_) {
      return null;
    }
  }

  static String? _visitorFrom(Map data) {
    final context = data['responseContext'];
    if (context is! Map) return null;
    final value = context['visitorData']?.toString() ?? '';
    return value.isEmpty ? null : value;
  }

  Map<String, String> _playerHeaders(Map<String, dynamic> client) =>
      <String, String>{
        'content-type': 'application/json',
        'accept-language': 'en-US,en;q=0.9',
        'x-youtube-client-name': '${client['name']}',
        'x-youtube-client-version': '${client['version']}',
        'user-agent': '${client['ua']}',
        'origin': 'https://www.youtube-nocookie.com',
      };

  String _playerBody(
    String id,
    Map<String, dynamic> client,
    String? visitor,
  ) {
    final requestClient = Map<String, dynamic>.from(client['client'] as Map);
    if (visitor != null && visitor.isNotEmpty) {
      requestClient['visitorData'] = visitor;
    }
    return jsonEncode(<String, dynamic>{
      'context': <String, dynamic>{
        'client': requestClient,
        'thirdParty': <String, String>{'embedUrl': 'https://www.youtube.com'},
      },
      'videoId': id,
      'contentCheckOk': true,
      'racyCheckOk': true,
      'playbackContext': <String, dynamic>{
        'contentPlaybackContext': <String, String>{
          'html5Preference': 'HTML5_PREF_WANTS',
        },
      },
    });
  }

  /// Tek InnerTube istemcisi. Hata/engel durumunda null döner; diğer
  /// istemciler aynı anda çalışmaya devam eder.
  Future<Uri?> _innerTubeClient(
    Map<String, dynamic> client,
    String id,
    _QualitySpec spec, {
    String? visitor,
    bool allowVisitorRefresh = true,
  }) async {
    try {
      final response = await _innerTubePost(
        Uri.parse(
          'https://www.youtube-nocookie.com/youtubei/v1/player'
          '?key=${client['key']}&prettyPrint=false',
        ),
        headers: _playerHeaders(client),
        body: _playerBody(id, client, visitor),
      );

      if (response.statusCode != 200) {
        _resolveDebug[id] =
            '${_resolveDebug[id] ?? ''}${client['name']}:${response.statusCode} ';
        return null;
      }
      final data = jsonDecode(response.body);
      if (data is! Map) return null;

      final status = data['playabilityStatus'];
      if (status is Map && status['status'] is String) {
        final value = status['status'] as String;
        if (value != 'OK') {
          _playabilityStatuses.putIfAbsent(id, () => <String>{}).add(value);
          _resolveDebug[id] =
              '${_resolveDebug[id] ?? ''}${client['name']}:$value ';
          final fresh = _visitorFrom(data);
          if (allowVisitorRefresh && fresh != null && fresh != visitor) {
            _visitorData = fresh;
            _visitorDataAt = DateTime.now();
            return await _innerTubeClient(
              client,
              id,
              spec,
              visitor: fresh,
              allowVisitorRefresh: false,
            );
          }
          return null;
        }
      }

      final streaming = data['streamingData'];
      if (streaming is! Map) return null;
      final formats = <Map>[
        ...(streaming['adaptiveFormats'] as List? ?? const []).whereType<Map>(),
        ...(streaming['formats'] as List? ?? const []).whereType<Map>(),
      ];
      return await _pickAudioUri(formats, spec);
    } catch (e) {
      _resolveDebug[id] =
          '${_resolveDebug[id] ?? ''}${client['name']}:err ';
      return null;
    }
  }

  static bool _isAudioFormat(Map format) {
    final mime = (format['mimeType'] ?? format['type'] ?? '').toString();
    if (mime.startsWith('audio/')) return true;
    final container = format['container']?.toString() ?? '';
    return container.startsWith('audio/');
  }

  static int? _itagOf(Map format) {
    final value = format['itag'];
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '');
  }

  static int _bitrateOf(Map format) {
    final value = format['bitrate'] ?? format['averageBitrate'] ?? 0;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? 0;
  }

  static Uri? _uriOf(Map format) {
    final url = format['url']?.toString() ?? '';
    if (url.isEmpty) return null;
    return Uri.tryParse(url);
  }

  /// Kalite kısıtına uyan ilk geçerli URI'yı döner. Eşleşme yoksa
  /// `low` en düşük, diğer seçenekler en yüksek bitrate'e düşer (hi-res/HDR).
  Future<Uri?> _pickAudioUri(List<Map> formats, _QualitySpec spec) async {
    final audio =
        formats.where(_isAudioFormat).where(_windowsPlayableFormat).toList();
    for (final itag in spec.itags) {
      for (final format in audio) {
        if (_itagOf(format) != itag) continue;
        final uri = _uriOf(format);
        if (uri != null && await _isUriUsable(uri)) return uri;
      }
    }
    if (audio.isEmpty) return null;
    audio.sort((a, b) => spec.preferHighestBitrate
        ? _bitrateOf(b).compareTo(_bitrateOf(a))
        : _bitrateOf(a).compareTo(_bitrateOf(b)));
    for (final format in audio) {
      final uri = _uriOf(format);
      if (uri != null && await _isUriUsable(uri)) return uri;
    }
    return null;
  }

  static const Map<String, dynamic> _visionosClient = {
    'key': 'AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8',
    'name': 'VISIONOS',
    'version': '1.02',
    'client': {
      'clientName': 'VISIONOS',
      'clientVersion': '1.02',
      'deviceMake': 'Apple',
      'deviceModel': 'RealityDevice17,1',
      'userAgent':
          'Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15',
      'osName': 'visionOS',
      'osVersion': '26.5.23O471',
      'hl': 'en',
      'gl': 'US',
      'timeZone': 'UTC',
      'utcOffsetMinutes': 0,
    },
    'ua':
        'Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15',
  };

  static const List<Map<String, dynamic>> _clients = [
    _visionosClient,
    {
      'key': 'AIzaSyA8eiZmM1FaDVjRy-df2KTyQ_vz_yYM39w',
      'name': 'ANDROID_VR',
      'version': '1.65.10',
      'client': {
        'clientName': 'ANDROID_VR',
        'clientVersion': '1.65.10',
        'deviceMake': 'Oculus',
        'deviceModel': 'Quest 3',
        'androidSdkVersion': 32,
        'osName': 'Android',
        'osVersion': '12L',
        'hl': 'en',
        'gl': 'US',
        'timeZone': 'UTC',
        'utcOffsetMinutes': 0,
      },
      'ua':
          'com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip',
    },
    {
      'key': 'AIzaSyA8eiZmM1FaDVjRy-df2KTyQ_vz_yYM39w',
      'name': 'ANDROID',
      'version': '20.10.38',
      'client': {
        'clientName': 'ANDROID',
        'clientVersion': '20.10.38',
        'androidSdkVersion': 35,
        'osName': 'Android',
        'osVersion': '15',
        'hl': 'en',
        'gl': 'US',
        'timeZone': 'UTC',
        'utcOffsetMinutes': 0,
      },
      'ua': 'com.google.android.youtube/20.10.38 (Linux; U; Android 15) gzip',
    },
    {
      'key': 'AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8',
      'name': 'WEB',
      'version': '2.20250312.04.00',
      'client': {
        'clientName': 'WEB',
        'clientVersion': '2.20250312.04.00',
        'hl': 'en',
        'gl': 'US',
        'timeZone': 'UTC',
        'utcOffsetMinutes': 0,
      },
      'ua':
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36',
    },
    {
      'key': 'AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8',
      'name': 'MWEB',
      'version': '2.20250312.04.00',
      'client': {
        'clientName': 'MWEB',
        'clientVersion': '2.20250312.04.00',
        'osName': 'Android',
        'osVersion': '14',
        'deviceMake': 'Mobile',
        'deviceModel': 'Mobile',
        'hl': 'en',
        'gl': 'US',
        'timeZone': 'UTC',
        'utcOffsetMinutes': 0,
      },
      'ua':
          'Mozilla/5.0 (Linux; Android 14; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Mobile Safari/537.36',
    },
    {
      'key': 'AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8',
      'name': 'WEB_EMBEDDED_PLAYER',
      'version': '1.20250310.01.00',
      'client': {
        'clientName': 'WEB_EMBEDDED_PLAYER',
        'clientVersion': '1.20250310.01.00',
        'clientScreen': 'EMBED',
        'hl': 'en',
        'gl': 'US',
        'timeZone': 'UTC',
        'utcOffsetMinutes': 0,
      },
      'ua':
          'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36',
    },
    {
      'key': 'AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8',
      'name': 'TVHTML5_SIMPLY_EMBEDDED_PLAYER',
      'version': '2.0',
      'client': {
        'clientName': 'TVHTML5_SIMPLY_EMBEDDED_PLAYER',
        'clientVersion': '2.0',
        'clientScreen': 'EMBED',
        'hl': 'en',
        'gl': 'US',
        'timeZone': 'UTC',
        'utcOffsetMinutes': 0,
      },
      'ua': 'Mozilla/5.0 (ChromiumStylePlatform) Cobalt/Version',
    },
  ];
}
