// Mobil veride Invidious/captcha sonrası devreye giren Piped arama yedeği.
// Ağ gerekmez; yalnızca yanıt → Track dönüşümü doğrulanır.

import 'package:cloudtune/core/youtube_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Piped arama yedeği', () {
    test('bozuk yanıt boş liste verir', () {
      expect(YoutubeService.tracksFromPipedSearch('Service has been shutdown'),
          isEmpty);
      expect(YoutubeService.tracksFromPipedSearch(<String, dynamic>{}), isEmpty);
    });

    test('stream sonuçları parçaya çevrilir', () {
      final tracks = YoutubeService.tracksFromPipedSearch({
        'items': [
          {
            'url': '/watch?v=zJY8z8v0xbo',
            'type': 'stream',
            'title': 'Burak Bulut & İrem Derici  - GARSON',
            'thumbnail': 'https://proxy.piped/vi/zJY8z8v0xbo/hq720.jpg',
            'uploaderName': 'Burak Bulut',
            'uploaderUrl': '/channel/UCFVzWCK50ZYWUhuIS6Y0C0A',
            'duration': 195,
          },
          {
            'url': '/watch?v=abcdefghijk',
            'title': 'GARSON - başka versiyon',
            'uploaderName': '',
            'duration': 180,
          },
        ],
      });

      expect(tracks, hasLength(2));
      expect(tracks.first.id, 'zJY8z8v0xbo');
      expect(tracks.first.title, contains('GARSON'));
      expect(tracks.first.artist, 'Burak Bulut');
      expect(tracks.first.artistId, 'UCFVzWCK50ZYWUhuIS6Y0C0A');
      expect(tracks.first.duration, const Duration(seconds: 195));
      expect(tracks.last.artist, 'Bilinmeyen');
      expect(tracks.last.duration, const Duration(seconds: 180));
    });
  });
}
