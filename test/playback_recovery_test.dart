import 'package:flutter_test/flutter_test.dart';

import 'package:cloudtune/core/player_controller.dart';

void main() {
  group('çalınamayan parça kurtarması', () {
    test('sonraki çalınabilir parçaya geçer', () {
      expect(
        PlayerController.recoverySkipIndex(
          currentIndex: 0,
          ids: const ['a', 'b', 'c'],
          failedIds: const <String>{},
        ),
        1,
      );
    });

    test('kuyruk sonunda başa sarar', () {
      expect(
        PlayerController.recoverySkipIndex(
          currentIndex: 2,
          ids: const ['a', 'b', 'c'],
          failedIds: const <String>{},
        ),
        0,
      );
    });

    test('önce başarısız olan parçaları atlar', () {
      expect(
        PlayerController.recoverySkipIndex(
          currentIndex: 0,
          ids: const ['a', 'b', 'c', 'd'],
          failedIds: const {'b', 'c'},
        ),
        3,
      );
    });

    test('tüm parçalar başarısızsa hata için null döner', () {
      expect(
        PlayerController.recoverySkipIndex(
          currentIndex: 0,
          ids: const ['a', 'b', 'c'],
          failedIds: const {'b', 'c'},
        ),
        isNull,
      );
    });

    test('tek parçalı kuyrukta atlanacak parça yoktur', () {
      expect(
        PlayerController.recoverySkipIndex(
          currentIndex: 0,
          ids: const ['a'],
          failedIds: const <String>{},
        ),
        isNull,
      );
      expect(
        PlayerController.recoverySkipIndex(
          currentIndex: -1,
          ids: const ['a', 'b'],
          failedIds: const <String>{},
        ),
        isNull,
      );
    });
  });

  group('next önizlemesi', () {
    test('normal geçişte hedef zaten _index olsa da parça açılır', () {
      expect(
        PlayerController.keepCurrentOnAdvance(
          queueEndRequested: false,
          targetEqualsCurrent: true,
          playing: true,
        ),
        isFalse,
      );
    });

    test('kuyruk sonu genişlemediyse aynı parça sıfırlanmaz', () {
      expect(
        PlayerController.keepCurrentOnAdvance(
          queueEndRequested: true,
          targetEqualsCurrent: true,
          playing: true,
        ),
        isTrue,
      );
      expect(
        PlayerController.keepCurrentOnAdvance(
          queueEndRequested: true,
          targetEqualsCurrent: false,
          playing: true,
        ),
        isFalse,
      );
    });

    test('önizleme susturduysa dokunuş anındaki durum kullanılır', () {
      expect(
        PlayerController.keepCurrentOnAdvance(
          queueEndRequested: true,
          targetEqualsCurrent: true,
          playing: true,
        ),
        isTrue,
      );
      expect(
        PlayerController.keepCurrentOnAdvance(
          queueEndRequested: true,
          targetEqualsCurrent: true,
          playing: false,
        ),
        isFalse,
      );
    });
  });
}
