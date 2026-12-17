import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:messenger_client/data/db_crypto.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('macOS keychain write/read/delete', (tester) async {
    const storage = appSecureStorage;
    const key = 'tiho_macos_smoke_key';
    await storage.delete(key: key);
    await storage.write(key: key, value: 'ok-42');
    final v = await storage.read(key: key);
    expect(v, equals('ok-42'));
    await storage.delete(key: key);
    expect(await storage.read(key: key), isNull);
  });
}
