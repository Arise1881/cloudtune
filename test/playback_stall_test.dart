// 3.0.65 stall watchdog saf mantığı: sessiz PLAYING'i canlı akıştan ayırır,
// aynı parçada tek retry sınırını uygular. Motor/UI gerekmez.

import 'package:cloudtune/core/player_controller.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('playbackHasProgressed', () {
    test('ilk örnekte ilerleme varsayılır', () {
      expect(
        playbackHasProgressed(
          position: Duration.zero,
          buffered: Duration.zero,
          playing: false,
          lastPosition: null,
          lastBuffered: null,
        ),
        isTrue,
      );
    });

    test('konum ilerlediyse ilerleme var', () {
      expect(
        playbackHasProgressed(
          position: const Duration(seconds: 1),
          buffered: Duration.zero,
          playing: true,
          lastPosition: Duration.zero,
          lastBuffered: Duration.zero,
          duration: const Duration(minutes: 3),
        ),
        isTrue,
      );
    });

    test('tampon yarım saniyeden fazla büyüdüyse ilerleme var', () {
      expect(
        playbackHasProgressed(
          position: Duration.zero,
          buffered: const Duration(milliseconds: 800),
          playing: true,
          lastPosition: Duration.zero,
          lastBuffered: Duration.zero,
          duration: const Duration(minutes: 3),
        ),
        isTrue,
      );
    });

    test('on-demand parçada PLAYING + 0 konum stall', () {
      expect(
        playbackHasProgressed(
          position: Duration.zero,
          buffered: Duration.zero,
          playing: true,
          lastPosition: Duration.zero,
          lastBuffered: Duration.zero,
          duration: const Duration(minutes: 3),
        ),
        isFalse,
      );
    });

    test('ready ama PLAYING değil ve konum 0: stall', () {
      expect(
        playbackHasProgressed(
          position: Duration.zero,
          buffered: Duration.zero,
          playing: false,
          lastPosition: Duration.zero,
          lastBuffered: Duration.zero,
          duration: const Duration(minutes: 3),
        ),
        isFalse,
      );
    });

    test('canlı/radyo akışında 0→0 ilerleme sayılır', () {
      expect(
        playbackHasProgressed(
          position: Duration.zero,
          buffered: Duration.zero,
          playing: true,
          lastPosition: Duration.zero,
          lastBuffered: Duration.zero,
        ),
        isTrue,
      );
    });
  });

  group('isStaleUriError', () {
    test('403 / Source error taze çözüm gerektirir', () {
      expect(isStaleUriError('PlatformException: Response code: 403'), isTrue);
      expect(isStaleUriError('ExoPlayerImplInternal: Source error'), isTrue);
    });

    test('diğer hatalar URI hatası sayılmaz', () {
      expect(isStaleUriError('SocketException: Network unreachable'), isFalse);
    });
  });

  group('shouldRetryStalledPlayback', () {
    bool retry({
      required String trackId,
      required String? lastTrackId,
      required int attempts,
      required int maxRetries,
    }) =>
        shouldRetryStalledPlayback(
          trackId: trackId,
          lastTrackId: lastTrackId,
          attempts: attempts,
          maxRetries: maxRetries,
        );

    test('yeni parça her zaman bir kez yeniden denenir', () {
      expect(
        retry(
          trackId: 'b',
          lastTrackId: 'a',
          attempts: 5,
          maxRetries: 1,
        ),
        isTrue,
      );
    });

    test('aynı parçada yalnızca bir otomatik retry', () {
      expect(
        retry(
          trackId: 'a',
          lastTrackId: 'a',
          attempts: 0,
          maxRetries: 1,
        ),
        isTrue,
      );
      expect(
        retry(
          trackId: 'a',
          lastTrackId: 'a',
          attempts: 1,
          maxRetries: 1,
        ),
        isFalse,
      );
    });
  });
}
