import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/flutter_secure_storage_interface.dart';
import 'package:stackwallet/utilities/idle_monitor.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_wallet_state.dart';

void main() {
  test('idle lock blocks access until a prompt explicitly succeeds', () async {
    final root = await Directory.systemTemp.createTemp('zcash_idle_');
    addTearDown(() => root.delete(recursive: true));
    final store = ZcashEncryptedWalletStateStore(
      path: '${root.path}/wallet.db',
      walletId: 'idle',
      network: 'main',
      accountFingerprint: 'account',
      secureStorage: FakeSecureStorage(),
    );
    addTearDown(store.close);
    final refused = throwsA(isA<ZcashStatePersistenceException>());
    // A prompt that something took away, or that was refused, comes back.
    final prompts = [for (var i = 0; i < 3; i++) Completer<bool?>()];
    var shown = 0;
    final idle = lockWhileIdle(() => prompts[shown++].future);
    await Future<void>.delayed(Duration.zero);
    await expectLater(store.load(), refused);
    await lockWhileIdle(() => fail('two simultaneous prompts'));
    for (final (index, answer) in [null, false].indexed) {
      prompts[index].complete(answer);
      await Future<void>.delayed(Duration.zero);
      expect(shown, index + 2);
      await expectLater(store.load(), refused);
    }
    prompts.last.complete(true);
    await idle;
    expect(await store.load(), isNull);
  });
}
