import 'package:flutter_test/flutter_test.dart';

import 'package:cloudtune/core/update_service.dart';

void main() {
  group('split ABI build karşılaştırma', () {
    test('ABI ofseti taban build numarasına indirgenir', () {
      expect(normalizedInstalledBuildCode(285), 285);
      expect(normalizedInstalledBuildCode(1285), 285);
      expect(normalizedInstalledBuildCode(2285), 285);
      expect(normalizedInstalledBuildCode(3285), 285);
      expect(normalizedInstalledBuildCode(4285), 285);
      expect(normalizedInstalledBuildCode(10000), 10000);
    });

    test('manifest build split APK kurulumundan yeniyse güncelleme açılır', () {
      expect(isNewerBuildCode(286, 2285), isTrue);
      expect(isNewerBuildCode(286, 1285), isTrue);
      expect(isNewerBuildCode(286, 4285), isTrue);
      expect(isNewerBuildCode(285, 2285), isFalse);
      expect(isNewerBuildCode(0, 2285), isFalse);
    });
  });
}
