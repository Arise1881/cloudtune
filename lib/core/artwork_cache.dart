import 'package:flutter_cache_manager/flutter_cache_manager.dart';

/// Kapakları yerel dosyaya indirip medya oturumuna `file://` URI olarak verir.
///
/// Android kilit ekranı/bildirimi uzak `artUri`'yi her geçişte yeniden
/// indiriyor; yeni parçada eski kapak birkaç saniye kalıyordu. Yerel dosya
/// geçiş anında hazır olur. `cached_network_image` ile aynı cache anahtarı
/// kullanıldığı için oynatıcı içi kapak da aynı indirmeyi paylaşır.
class ArtworkCache {
  ArtworkCache._();

  static final ArtworkCache instance = ArtworkCache._();

  final Map<String, Future<Uri?>> _pending = <String, Future<Uri?>>{};

  /// `CoverImage` varsayılan anahtarı `$url#epoch`; yeni oturumda epoch 0'dır.
  static const String _cacheKeySuffix = '#0';

  Future<Uri?> cache(String rawUrl) {
    final url = rawUrl.trim();
    if (url.isEmpty) return Future<Uri?>.value(null);
    final running = _pending[url];
    if (running != null) return running;
    final job = _download(url);
    _pending[url] = job;
    job.whenComplete(() => _pending.remove(url));
    return job;
  }

  Future<Uri?> _download(String url) async {
    final local = await _try(url);
    if (local != null) return local;
    final fallback = _swapHost(url);
    if (fallback == null || fallback == url) return null;
    return _try(fallback);
  }

  Future<Uri?> _try(String url) async {
    try {
      final file = await DefaultCacheManager().getSingleFile(
        url,
        key: '$url$_cacheKeySuffix',
      );
      if (!file.existsSync()) return null;
      return Uri.file(file.path);
    } catch (_) {
      return null;
    }
  }

  /// `i.ytimg.com` bazı ağlarda çözümlenmediğinde `img.youtube.com` devreye
  /// girer. CoverImage ile aynı yedek CDN sırası korunur.
  static String? _swapHost(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    if (uri.host == 'i.ytimg.com') {
      return uri.replace(host: 'img.youtube.com').toString();
    }
    if (uri.host == 'img.youtube.com') {
      return uri.replace(host: 'i.ytimg.com').toString();
    }
    return null;
  }
}
