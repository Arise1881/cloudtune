import 'package:flutter_test/flutter_test.dart';

import 'package:cloudtune/core/update_service.dart';

void main() {
  group('split ABI build karşılaştırma', () {
    test('ABI ofseti taban build numarasına indirgenir', () {
      expect(normalizedInstalledBuildCode(284), 284);
      expect(normalizedInstalledBuildCode(2284), 284);
      expect(normalizedInstalledBuildCode(2285), 285);
      expect(normalizedInstalledBuildCode(4284), 4284);
    });

    test('manifest build split APK kurulumundan yeniyse güncelleme açılır', () {
      expect(isNewerBuildCode(285, 2284), isTrue);
      expect(isNewerBuildCode(284, 2284), isFalse);
      expect(isNewerBuildCode(284, 2283), isTrue);
      expect(isNewerBuildCode(0, 2284), isFalse);
    });
  });
}
