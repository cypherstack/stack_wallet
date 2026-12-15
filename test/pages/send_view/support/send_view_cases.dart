import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/balance.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/utxo.dart';
import 'package:stackwallet/models/paynym/paynym_account_lite.dart';
import 'package:stackwallet/models/send_view_auto_fill_data.dart';
import 'package:stackwallet/pages/namecoin_names/sub_widgets/transfer_option_widget.dart';
import 'package:stackwallet/pages/send_view/confirm_transaction_view.dart';
import 'package:stackwallet/pages/send_view/frost_ms/recipient.dart';
import 'package:stackwallet/pages/send_view/send_form/address.dart';
import 'package:stackwallet/pages/send_view/send_view.dart';
import 'package:stackwallet/pages/send_view/sol_token_send_view.dart';
import 'package:stackwallet/pages/send_view/token_send_view.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/desktop_send.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/desktop_sol_token_send.dart';
import 'package:stackwallet/pages_desktop_specific/my_stack_view/wallet_view/sub_widgets/desktop_token_send.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/clipboard_interface.dart';
import 'package:stackwallet/wallets/wallet/wallet.dart';
import 'package:stackwallet/widgets/fee_slider.dart';

import 'fake_wallets.dart';
import 'send_view_harness.dart';

/// What a view takes besides its wallet. [paynym] and [autoFill] reach the
/// coin views alone.
typedef ViewArgs = ({
  PaynymAccountLite? paynym,
  ClipboardInterface clipboard,
  SendViewAutoFillData? autoFill,
});

const ViewArgs _noViewArgs = (
  paynym: null,
  clipboard: ClipboardWrapper(),
  autoFill: null,
);

class SendViewCase {
  const SendViewCase({
    required this.name,
    required this.desktop,
    required this.view,
    required this.addressField,
    this.cryptoAmountField = _cryptoAmountField,
    required this.defaultWallet,
    required this.address,
    required this.feeEstimator,
    this.pasteAddressButton = const Key("sendViewPasteAddressFieldButtonKey"),
    this.scanButton = const Key("sendViewScanQrButtonKey"),
    this.tokenOverrides,
  });

  final String name;
  final bool desktop;
  final Widget Function(Wallet wallet, [ViewArgs args]) view;
  final Key addressField;
  final Key cryptoAmountField;
  final Key pasteAddressButton;
  final Key scanButton;

  final List<Override> Function(Wallet wallet)? tokenOverrides;

  final Wallet Function() defaultWallet;

  /// An address of [defaultWallet]'s coin.
  final String address;

  final FakeWallet Function(Wallet wallet) feeEstimator;

  String get previewLabel => desktop ? "Preview send" : "Preview";

  Future<void> pump(
    WidgetTester tester, {
    Wallet? wallet,
    PaynymAccountLite? paynym,
    ClipboardInterface clipboard = const ClipboardWrapper(),
    SendViewAutoFillData? autoFill,
    List<Override> overrides = const [],
    Balance? balance,
    HarnessPrefs? prefs,
    RouteFactory? onGenerateRoute,
  }) async {
    assert(
      tokenOverrides == null || (paynym == null && autoFill == null),
      "The token views take no PayNym or prefilled contact.",
    );
    final w = wallet ?? defaultWallet();
    await pumpSendView(
      tester,
      wallet: w,
      desktop: desktop,
      view: view(w, (paynym: paynym, clipboard: clipboard, autoFill: autoFill)),
      balance: balance,
      prefs: prefs,
      onGenerateRoute: onGenerateRoute,
      overrides: [...?tokenOverrides?.call(w), ...overrides],
    );
  }

  bool previewEnabled(WidgetTester tester) => tester
      .widget<TextButton>(find.widgetWithText(TextButton, previewLabel))
      .enabled;

  Future<void> scan(WidgetTester tester, String content) async {
    scannerOf(tester).rawContent = content;
    await tester.tap(find.byKey(scanButton));
    // A focused view first waits 75 ms for the keyboard to close.
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
  }

  Future<void> preview(WidgetTester tester, {String? label}) async {
    await tester.tap(find.text(label ?? previewLabel));
    // The views keep the building dialog up for at least 2.5 s.
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
  }

  Future<void> openFeeChoice(WidgetTester tester, String fee) async {
    await tester.tap(
      desktop
          ? find.text("Edit", findRichText: true)
          : find.textContaining(fee).last,
    );
    await tester.pumpAndSettle();
  }

  @override
  String toString() => name;
}

Amount? coinSendAmount(WidgetTester tester) => tester
    .state<CoinSendAddress<ConsumerStatefulWidget>>(
      find.byWidgetPredicate((w) => w is SendView || w is DesktopSend),
    )
    .sendAmount;

const _cryptoAmountField = Key("amountInputFieldCryptoTextFieldKey");
const memoField = Key("sendViewMemoFieldKey");
const _desktopTokenPasteAddressButton = Key(
  "sendTokenViewPasteAddressFieldButtonKey",
);

final mobileCoin = SendViewCase(
  name: "mobile",
  desktop: false,
  view: (wallet, [args = _noViewArgs]) => SendView(
    walletId: wallet.walletId,
    coin: wallet.cryptoCurrency,
    accountLite: args.paynym,
    clipboard: args.clipboard,
    autoFillData: args.autoFill,
  ),
  addressField: const Key("sendViewAddressFieldKey"),
  defaultWallet: FakeBitcoinWallet.new,
  address: btcAddress,
  feeEstimator: (wallet) => wallet as FakeWallet,
);

final desktopCoin = SendViewCase(
  name: "desktop",
  desktop: true,
  view: (wallet, [args = _noViewArgs]) => DesktopSend(
    walletId: wallet.walletId,
    accountLite: args.paynym,
    clipboard: args.clipboard,
    autoFillData: args.autoFill,
  ),
  addressField: const Key("sendViewAddressFieldKey"),
  defaultWallet: FakeBitcoinWallet.new,
  address: btcAddress,
  feeEstimator: (wallet) => wallet as FakeWallet,
);

final coinCases = [mobileCoin, desktopCoin];

List<Override> _ethToken(Wallet wallet) =>
    ethTokenOverrides((wallet as FakeEthereumWallet).tokenWallet);

List<Override> _solToken(Wallet wallet) =>
    solTokenOverrides((wallet as FakeSolanaWallet).tokenWallet);

FakeWallet _ethTokenFees(Wallet wallet) =>
    (wallet as FakeEthereumWallet).tokenWallet;

// Solana token fees are the parent wallet's.
FakeWallet _solTokenFees(Wallet wallet) => wallet as FakeSolanaWallet;

final mobileEthToken = SendViewCase(
  name: "mobile Ethereum token",
  desktop: false,
  view: (wallet, [args = _noViewArgs]) => TokenSendView(
    walletId: wallet.walletId,
    coin: wallet.cryptoCurrency,
    tokenContract: testEthContract,
    clipboard: args.clipboard,
  ),
  addressField: const Key("tokenSendViewAddressFieldKey"),
  pasteAddressButton: const Key("tokenSendViewPasteAddressFieldButtonKey"),
  tokenOverrides: _ethToken,
  defaultWallet: FakeEthereumWallet.new,
  address: ethAddress,
  feeEstimator: _ethTokenFees,
);

final desktopEthToken = SendViewCase(
  name: "desktop Ethereum token",
  desktop: true,
  view: (wallet, [args = _noViewArgs]) =>
      DesktopTokenSend(walletId: wallet.walletId, clipboard: args.clipboard),
  addressField: const Key("sendViewAddressFieldKey"),
  pasteAddressButton: _desktopTokenPasteAddressButton,
  tokenOverrides: _ethToken,
  defaultWallet: FakeEthereumWallet.new,
  address: ethAddress,
  feeEstimator: _ethTokenFees,
);

final mobileSolToken = SendViewCase(
  name: "mobile Solana token",
  desktop: false,
  view: (wallet, [args = _noViewArgs]) => SolTokenSendView(
    walletId: wallet.walletId,
    tokenMint: testSolContract.address,
    clipboard: args.clipboard,
  ),
  addressField: const Key("solTokenSendViewAddressFieldKey"),
  pasteAddressButton: const Key("solTokenSendViewPasteAddressFieldButtonKey"),
  cryptoAmountField: const Key("solAmountInputFieldCryptoTextFieldKey"),
  scanButton: const Key("solSendViewScanQrButtonKey"),
  tokenOverrides: _solToken,
  defaultWallet: FakeSolanaWallet.new,
  address: solAddress,
  feeEstimator: _solTokenFees,
);

final desktopSolToken = SendViewCase(
  name: "desktop Solana token",
  desktop: true,
  view: (wallet, [args = _noViewArgs]) =>
      DesktopSolTokenSend(walletId: wallet.walletId, clipboard: args.clipboard),
  addressField: const Key("sendViewAddressFieldKey"),
  pasteAddressButton: _desktopTokenPasteAddressButton,
  tokenOverrides: _solToken,
  defaultWallet: FakeSolanaWallet.new,
  address: solAddress,
  feeEstimator: _solTokenFees,
);

final nameTransfer = SendViewCase(
  name: "name transfer",
  desktop: false,
  view: (wallet, [args = _noViewArgs]) => TransferOptionWidget(
    walletId: wallet.walletId,
    clipboard: args.clipboard,
    utxo: UTXO(
      walletId: wallet.walletId,
      txid: "txid",
      vout: 0,
      value: 1000000,
      name: "",
      isBlocked: false,
      blockedReason: null,
      isCoinbase: false,
      blockHash: null,
      blockHeight: null,
      blockTime: null,
    ),
  ),
  addressField: const Key("nameTransferViewAddressFieldKey"),
  pasteAddressButton: const Key("nameTransferPasteAddressFieldButtonKey"),
  scanButton: const Key("nameTransferScanQrButtonKey"),
  defaultWallet: FakeNamecoinWallet.new,
  address: "MvfhHcvMJr1BEyw2Y7A8AJJGpc3rCHJoi8",
  feeEstimator: (wallet) => wallet as FakeWallet,
);

final ethTokenCases = [mobileEthToken, desktopEthToken];
final solTokenCases = [mobileSolToken, desktopSolToken];
final tokenCases = [...ethTokenCases, ...solTokenCases];
final allCases = [...coinCases, ...tokenCases];
final addressViews = [...allCases, nameTransfer];

/// Recipient forms reuse the view's keys.
Finder _inView(Key key) => find.byElementPredicate(
  (element) =>
      element.widget.key == key &&
      element.findAncestorWidgetOfExactType<Recipient>() == null,
);

String fieldText(WidgetTester tester, Key key) =>
    tester.widget<TextField>(_inView(key)).controller!.text;

int cursor(WidgetTester tester, Key key) =>
    tester.widget<TextField>(_inView(key)).controller!.selection.baseOffset;

Future<void> enterField(WidgetTester tester, Key key, String text) async {
  await tester.enterText(_inView(key), text);
  await tester.pumpAndSettle();
}

Future<void> sendFrom(WidgetTester tester, String balance) async {
  await tester.tap(
    find.textContaining(RegExp(r"^(Public|Private) balance$")).last,
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text(balance).last);
  await tester.pumpAndSettle();
}

Future<void> pick(WidgetTester tester, String feeRate) async {
  await tester.tap(find.textContaining(feeRate).last);
  await tester.pumpAndSettle();
}

int sliderRate(WidgetTester tester) => int.parse(
  tester
      .widget<Text>(
        find.descendant(
          of: find.byType(FeeSlider),
          matching: find.textContaining(RegExp(r"^[0-9]+$")),
        ),
      )
      .data!,
);

Future<int> setCustomRate(WidgetTester tester) async {
  await tester.tap(find.text("Custom").last);
  await tester.pumpAndSettle();
  await tester.drag(find.byType(Slider), const Offset(2000, 0));
  await tester.pumpAndSettle();
  return sliderRate(tester);
}

Future<void> settle(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 1));
  await tester.pumpAndSettle();
}

/// Stops before the 500 ms after which the fee follows a typed amount.
Future<void> pumpBriefly(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 100));
  await tester.pump(const Duration(milliseconds: 100));
}

String? noteSent(WidgetTester tester) => tester
    .widget<ConfirmTransactionView>(find.byType(ConfirmTransactionView))
    .txData
    .note;

Future<void> sent(WidgetTester tester) async {
  final confirmation = find.byType(ConfirmTransactionView);
  tester.widget<ConfirmTransactionView>(confirmation).onSuccess();
  Navigator.of(tester.element(confirmation)).pop();
  await tester.pumpAndSettle();
}

/// A pumped send view with what a test does to it and reads from it.
class SendForm {
  SendForm(this.tester, this.view, this.wallet, this.clipboard);

  final WidgetTester tester;
  final SendViewCase view;
  final Wallet wallet;
  final ClipboardInterface clipboard;

  /// A payment request to the address of the view, without parameters.
  String get request => "${wallet.cryptoCurrency.uriScheme}:${view.address}";

  String get address => fieldText(tester, view.addressField);
  String get amount => fieldText(tester, view.cryptoAmountField);
  String get memo => fieldText(tester, memoField);
  bool get previewEnabled => view.previewEnabled(tester);
  FakeWallet get fake => wallet as FakeWallet;

  /// Where the cursor is in the address field.
  int get caret => cursor(tester, view.addressField);

  Future<void> type(String text) => enterField(tester, view.addressField, text);

  Future<void> typeAmount(String text) =>
      enterField(tester, view.cryptoAmountField, text);

  Future<void> typeMemo(String text) => enterField(tester, memoField, text);

  /// What the keyboard sends for an edit leaving the cursor at [caret].
  Future<void> edit(
    String text,
    int caret, {
    TextRange composing = TextRange.empty,
  }) async {
    tester.testTextInput.updateEditingValue(
      TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: caret),
        composing: composing,
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> scan(String content) => view.scan(tester, content);

  Future<void> preview() => view.preview(tester);

  Future<void> tap(Finder finder) async {
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> copy(String text) =>
      clipboard.setData(ClipboardData(text: text));

  Future<void> paste(String text) async {
    await copy(text);
    await tap(find.byKey(view.pasteAddressButton));
  }

  Future<void> clearAddress() =>
      tap(find.byKey(const Key("sendViewClearAddressFieldButtonKey")));
}

/// Views to test on, with what each is pumped with.
class SendViews {
  const SendViews(
    this.views, {
    this.wallet,
    this.clipboard = FakeClipboard.new,
    this.balance,
    this.paynym,
    this.autoFill,
    this.overrides = const [],
  });

  final Iterable<SendViewCase> views;

  /// Null for the wallet of each view.
  final Wallet Function()? wallet;
  final ClipboardInterface Function() clipboard;
  final Balance? balance;
  final PaynymAccountLite? paynym;
  final SendViewAutoFillData? autoFill;
  final List<Override> overrides;

  void test(String description, Future<void> Function(SendForm form) body) {
    for (final view in views) {
      testWithoutAnimation("$description ($view)", (tester) async {
        final form = SendForm(
          tester,
          view,
          (wallet ?? view.defaultWallet)(),
          clipboard(),
        );
        await view.pump(
          tester,
          wallet: form.wallet,
          clipboard: form.clipboard,
          balance: balance,
          paynym: paynym,
          autoFill: autoFill,
          overrides: overrides,
        );
        await body(form);
      });
    }
  }
}

extension SendViewTests on Iterable<SendViewCase> {
  void test(String description, Future<void> Function(SendForm form) body) =>
      SendViews(this).test(description, body);
}

final onFiro = SendViews(coinCases, wallet: FakeFiroWallet.new);
final onBitcoinsv = SendViews(coinCases, wallet: FakeBitcoinsvWallet.new);
final onSolana = SendViews(coinCases, wallet: FakeSolanaWallet.new);
final onEpicCash = SendViews(coinCases, wallet: FakeEpiccashWallet.new);
final onMonero = SendViews(coinCases, wallet: FakeMoneroWallet.new);
final onStellar = SendViews(coinCases, wallet: FakeStellarWallet.new);
final onEthereum = SendViews(coinCases, wallet: FakeEthereumWallet.new);
