// Hızlı next/prev dokunuşlarının net hedef indeksi. UI/ExoPlayer gerekmez;
// PlayerController'ın saf kuyruk hesabı doğrudan test edilir.

import 'package:cloudtune/core/player_controller.dart';
import 'package:flutter_test/flutter_test.dart';

int target({
  required int base,
  required int steps,
  required int length,
  RepeatMode mode = RepeatMode.off,
  bool seekAbsorbed = false,
}) =>
    PlayerController.advanceTargetIndex(
      base: base,
      steps: steps,
      seekAbsorbed: seekAbsorbed,
      length: length,
      repeatMode: mode,
    );

void main() {
  group('hızlı geçiş hedefi', () {
    test('ara parçalar beklenmeden son hedefe gidilir', () {
      expect(target(base: 1, steps: 5, length: 20), 6);
      expect(target(base: 1, steps: -3, length: 20), 0);
    });

    test('ilk geri dokunuşu başa dönme olarak tüketilir', () {
      expect(target(base: 6, steps: -1, length: 20, seekAbsorbed: true), 6);
      expect(target(base: 6, steps: -5, length: 20, seekAbsorbed: true), 2);
    });

    test('karışık dokunuşlar net toplamı korur', () {
      expect(target(base: 4, steps: 1, length: 20), 5);
      expect(target(base: 4, steps: 0, length: 20), 4);
      expect(target(base: 4, steps: 3, length: 20, seekAbsorbed: true), 8);
    });

    test('tekrar kapalıyken sınırlar, açıkken döngü uygulanır', () {
      expect(target(base: 18, steps: 5, length: 20), 19);
      expect(target(base: 0, steps: -2, length: 20), 0);
      expect(
        target(base: 19, steps: 2, length: 20, mode: RepeatMode.all),
        1,
      );
      expect(
        target(base: 0, steps: -1, length: 20, mode: RepeatMode.all),
        19,
      );
    });

    test('boş kuyruk güvenli', () {
      expect(target(base: 0, steps: 1, length: 0), -1);
    });
  });

  group('bildirim/kapsül tuşları', () {
    test('kuyruk sonunda ileri radyo veya tekrar ile etkin kalır', () {
      expect(
        PlayerController.advanceAvailable(
          index: 19,
          length: 20,
          repeatAll: false,
          radioUsable: false,
        ),
        isFalse,
      );
      expect(
        PlayerController.advanceAvailable(
          index: 19,
          length: 20,
          repeatAll: false,
          radioUsable: true,
        ),
        isTrue,
      );
      expect(
        PlayerController.advanceAvailable(
          index: 19,
          length: 20,
          repeatAll: true,
          radioUsable: false,
        ),
        isTrue,
      );
    });

    test('ilk parçada geri yalnızca tekrar açıkken etkin kalır', () {
      expect(
        PlayerController.retreatAvailable(
          index: 0,
          length: 20,
          repeatAll: false,
        ),
        isFalse,
      );
      expect(
        PlayerController.retreatAvailable(
          index: 0,
          length: 20,
          repeatAll: true,
        ),
        isTrue,
      );
      expect(
        PlayerController.retreatAvailable(
          index: 5,
          length: 20,
          repeatAll: false,
        ),
        isTrue,
      );
    });

    test('boş kuyrukta tuş görünmez', () {
      expect(
        PlayerController.advanceAvailable(
          index: -1,
          length: 0,
          repeatAll: true,
          radioUsable: true,
        ),
        isFalse,
      );
      expect(
        PlayerController.retreatAvailable(
          index: -1,
          length: 0,
          repeatAll: true,
        ),
        isFalse,
      );
    });
  });

  group('geri dokunuşu başa dönme', () {
    test('önceki parça tuşu konum ne olursa olsun parçaya geçer', () {
      expect(
        PlayerController.shouldAbsorbSeek(
          absorbSeek: false,
          delta: -1,
          position: const Duration(seconds: 30),
        ),
        isFalse,
      );
      expect(target(base: 6, steps: -1, length: 20, seekAbsorbed: false), 5);
    });

    test('medya tuşu 4 saniyeden sonra başa dönme olarak yutulur', () {
      expect(
        PlayerController.shouldAbsorbSeek(
          absorbSeek: true,
          delta: -1,
          position: const Duration(seconds: 30),
        ),
        isTrue,
      );
      expect(
        PlayerController.shouldAbsorbSeek(
          absorbSeek: true,
          delta: -1,
          position: const Duration(seconds: 2),
        ),
        isFalse,
      );
      expect(
        PlayerController.shouldAbsorbSeek(
          absorbSeek: true,
          delta: 1,
          position: const Duration(seconds: 30),
        ),
        isFalse,
      );
    });
  });
}
