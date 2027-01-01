import 'package:flutter_test/flutter_test.dart';
import 'package:messenger_client/screens/chat_screen.dart';

void main() {
  group('подпись счётчика реакций', () {
    test('единица и ноль не показываются — только эмодзи', () {
      expect(reactionCountLabel(0), isEmpty);
      expect(reactionCountLabel(1), isEmpty);
    });

    test('начиная с двойки — число через пробел после эмодзи', () {
      expect(reactionCountLabel(2), ' 2');
      expect(reactionCountLabel(10), ' 10');
    });
  });
}
