import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:path/path.dart' as p;
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/utxo.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/wallet/impl/monero_wallet.dart';
import 'package:stackwallet/wl_gen/interfaces/cs_monero_interface.dart';
import 'package:stackwallet/wl_gen/interfaces/cs_salvium_interface.dart'
    show WrappedWallet;

import '../support/isar_test_utils.dart';

class _OfflineWallet extends MoneroWallet {
  _OfflineWallet() : super(CryptoCurrencyNetwork.stage);

  @override
  String get walletId => 'offline-stagenet';
}

// Requires the packaged wallet2 library on the host's library search path.
// flutter test --dart-define=TEST_NATIVE_MONERO=true <this file>
void main() {
  const enabled = bool.fromEnvironment('TEST_NATIVE_MONERO');

  test(
    'mainnet permits 111 in an integrated address but rejects a zero key',
    () {
      final main = Monero(CryptoCurrencyNetwork.main);
      expect(
        main.validateAddress(
          '4BNEGqaaFkvVp94FTL8a7ZF1necALFgyrf5iEq1qimCQdpRkCnvYsDiHXFKFs1mgx'
          'kXqkpNQ7jGmk54sDTXM462vd8UVTesKew1119FCuT',
        ),
        isTrue,
      );
      expect(
        main.validateAddress(
          '41d7FXjswpK111111111111111111111111111111111129m9Cn36MvHXFKFs1mgx'
          'kXqkpNQ7jGmk54sDTXM462vRUqq2o9',
        ),
        isFalse,
      );
    },
    skip: !enabled,
  );

  test(
    'create, reopen, seed and view-only recovery preserve stagenet identity',
    () async {
      final dir = await Directory.systemTemp.createTemp('monero-stagenet-');
      addTearDown(() => dir.delete(recursive: true));

      // LibMoneroWallet starts a UTXO watcher even without a daemon.
      await initializeTestIsar();
      final isar = await Isar.open([UTXOSchema], directory: dir.path);
      addTearDown(() => isar.close());
      await MainDB.instance.initMainDB(mock: isar);
      final wallet = _OfflineWallet()..mainDB = MainDB.instance;

      final path = p.join(dir.path, 'created');
      const password = 'disposable-wallet';
      final created = await wallet.getCreatedWallet(
        path: path,
        password: password,
        wordCount: wallet.cryptoCurrency.defaultSeedPhraseLength,
        seedOffset: '',
      );
      final String expected, mnemonic, viewKey;
      try {
        wallet.wallet = created;
        expected = (await wallet.addressFor(index: 0)).value;
        wallet.wallet = null;
        expect(expected, startsWith('5'));
        expect(wallet.cryptoCurrency.validateAddress(expected), isTrue);
        mnemonic = await csMonero.getSeed(created);
        viewKey = await csMonero.getPrivateViewKey(created);
      } finally {
        await csMonero.close(created, save: true);
      }

      Future<void> checkIdentity(WrappedWallet native) async {
        try {
          expect(await csMonero.getAddress(native), expected);
        } finally {
          await csMonero.close(native);
        }
      }

      await checkIdentity(
        await wallet.loadWallet(path: path, password: password),
      );
      await checkIdentity(
        await wallet.getRestoredWallet(
          path: p.join(dir.path, 'restored'),
          password: password,
          mnemonic: mnemonic,
          seedOffset: '',
        ),
      );
      await checkIdentity(
        await wallet.getRestoredFromViewKeyWallet(
          path: p.join(dir.path, 'view'),
          password: password,
          address: expected,
          privateViewKey: viewKey,
        ),
      );
    },
    skip: !enabled,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
