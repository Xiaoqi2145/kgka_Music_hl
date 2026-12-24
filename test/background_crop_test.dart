import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';

void main() {
  group('BackgroundCrop', () {
    test('keeps a valid crop unchanged', () {
      const crop = BackgroundCrop(left: .1, top: .2, width: .5, height: .6);
      expect(crop.normalized(), crop);
    });

    test('clamps crop inside the source image', () {
      const crop = BackgroundCrop(left: .9, top: .8, width: .5, height: .5);
      final normalized = crop.normalized();
      expect(normalized.left, .5);
      expect(normalized.top, .5);
      expect(normalized.right, 1);
      expect(normalized.bottom, 1);
    });

    test('enforces a minimum crop size', () {
      const crop = BackgroundCrop(left: 0, top: 0, width: 0, height: 0);
      final normalized = crop.normalized();
      expect(normalized.width, .05);
      expect(normalized.height, .05);
    });

    test('restores persisted crop values', () {
      final crop = BackgroundCrop.fromJson(['0.1', '0.2', '0.5', '0.6']);
      expect(crop, isNotNull);
      expect(crop!.left, closeTo(.1, .0001));
      expect(crop.top, closeTo(.2, .0001));
      expect(crop.width, closeTo(.5, .0001));
      expect(crop.height, closeTo(.6, .0001));
    });

    test('rejects malformed persisted values', () {
      expect(BackgroundCrop.fromJson(null), isNull);
      expect(BackgroundCrop.fromJson(['a', 'b', 'c', 'd']), isNull);
      expect(BackgroundCrop.fromJson(['1', '2']), isNull);
    });
  });
}
