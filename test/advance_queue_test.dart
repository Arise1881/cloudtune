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
}
