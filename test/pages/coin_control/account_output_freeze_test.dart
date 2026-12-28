import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:isar_community/isar.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/address_label.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/utxo.dart';
import 'package:stackwallet/pages/coin_control/set_outputs_frozen.dart';
import 'package:stackwallet/pages/coin_control/utxo_details_view.dart';
import 'package:stackwallet/wallets/isar/providers/wallet_info_provider.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/accounts_interface.dart';
import 'package:stackwallet/wallets/wallet/wallet_mixin_interfaces/hd_accounts_interface.dart';
import 'package:stackwallet/widgets/custom_buttons/simple_edit_button.dart';

import '../send_view/support/fake_wallets.dart';
import '../send_view/support/send_view_harness.dart';

class _Wallet extends FakeBitcoinWallet implements HDAccountsInterface {
  @override
  late final accountSession = AccountSession(walletId)
    ..replace([
      for (final id in ['0', '1'])
        WalletAccount(
          ref: WalletAccountRef(walletId, id),
          label: id,
          receivingAddress: 'address$id',
          balance: testBalance('1', 8),
        ),
    ]);
  @override
  Set<AccountOperation> get accountOperations => {AccountOperation.spend};

  int refreshes = 0;

  @override
  Future<void> updateBalance() async {
    refreshes++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(setUpSendViews);
  late _Wallet wallet;
  late Isar db;
  late UTXO output;
  setUp(() async {
    wallet = _Wallet();
    wallet.accountSession.select(wallet.accountSession.accounts.first.ref);
    final dir = await Directory.systemTemp.createTemp('account-freeze-');
    addTearDown(() => dir.delete(recursive: true));
    db = await Isar.open(
      [UTXOSchema, AddressLabelSchema],
      directory: dir.path,
      name: 'account-output-freeze',
      inspector: false,
    );
    addTearDown(db.close);
    await MainDB.instance.initMainDB(mock: db);
    output = UTXO(
      walletId: wallet.walletId,
      txid: 'synthetic',
      vout: 0,
      value: 42,
      name: '',
      isBlocked: false,
      blockedReason: null,
      isCoinbase: false,
      blockHash: 'block',
      blockHeight: 5,
      blockTime: 100,
      address: 'address0',
      otherData: '{"accountId":"0"}',
    );
    await MainDB.instance.putUTXO(output);
  });

  Future<void> toggle(
    AccountSource? source,
    List<UTXO> rows, {
    bool frozen = true,
  }) => updateOutputFreeze(wallet, rows, source: source, frozen: frozen);

  for (final desktop in [false, true]) {
    testWidgets('output details hide on an account switch (desktop $desktop)', (
      tester,
    ) async {
      await pumpSendView(
        tester,
        wallet: wallet,
        desktop: desktop,
        overrides: [pWalletChainHeight(wallet.walletId).overrideWithValue(10)],
        view: UtxoDetailsView(walletId: wallet.walletId, utxoId: output.id),
      );
      expect(find.text(output.address!), findsOneWidget);
      final edit = tester
          .widget<SimpleEditButton>(find.byType(SimpleEditButton))
          .onValueChanged!;
      wallet.accountSession.select(wallet.accountSession.accounts.last.ref);
      await tester.pumpAndSettle();
      expect(find.text(output.address!), findsNothing);
      expect(find.text('Output unavailable. Close details.'), findsOneWidget);
      await tester.runAsync(() async {
        await MainDB.instance.putUTXO(output.copyWith(isBlocked: true));
        edit('late rename');
        await db.writeTxn(() async {});
        final current = (await db.utxos.get(output.id))!;
        expect(current.isBlocked, isTrue);
        expect(current.name, isEmpty);
      });
      expect(tester.takeException(), isNull);
    });
  }

  test('an old screen cannot change a sibling or revive its source', () async {
    final session = wallet.accountSession;
    final old = session.source!;
    session.select(session.accounts.last.ref);
    await expectLater(toggle(old, [output]), throwsStateError);
    await expectLater(toggle(session.source, [output]), throwsStateError);
    session.select(old.ref);
    await expectLater(toggle(old, [output]), throwsStateError);
    expect((await db.utxos.get(output.id))!.isBlocked, isFalse);
  });

  test('a stale row cancels the batch without resurrecting outputs', () async {
    final source = wallet.accountSession.source;
    final stale = output.copyWith(id: Isar.autoIncrement, vout: 1);
    await MainDB.instance.putUTXO(stale);
    await MainDB.instance.putUTXO(stale.copyWith(used: true));
    await expectLater(toggle(source, [output, stale]), throwsStateError);
    expect((await db.utxos.get(stale.id))!.used, isTrue);
    await db.writeTxn(() => db.utxos.delete(stale.id));
    await expectLater(toggle(source, [output, stale]), throwsStateError);
    expect(await db.utxos.get(stale.id), isNull);
    expect((await db.utxos.get(output.id))!.isBlocked, isFalse);
  });

  test(
    'freezing updates live rows, invalidates drafts and refreshes balances',
    () async {
      final session = wallet.accountSession;
      final source = session.source!;
      await MainDB.instance.putUTXO(output.copyWith(blockHeight: 7));
      await toggle(source, [output]);
      final frozen = (await db.utxos.get(output.id))!;
      expect(frozen.isBlocked, isTrue);
      expect(frozen.blockHeight, 7);
      expect(session.source, isNot(same(source)));
      expect(session.source?.ref, source.ref);
      await toggle(session.source, [frozen], frozen: false);
      expect((await db.utxos.get(output.id))!.isBlocked, isFalse);
      expect(wallet.refreshes, 2);
    },
  );
}
