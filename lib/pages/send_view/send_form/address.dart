import 'dart:convert';

import 'package:cs_openalias/cs_openalias.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../models/isar/models/blockchain_data/address.dart';
import '../../../notifications/show_flush_bar.dart';
import '../../../providers/global/barcode_scanner_provider.dart';
import '../../../providers/global/wallets_provider.dart';
import '../../../providers/ui/preview_tx_button_state_provider.dart';
import '../../../providers/wallet/public_private_balance_state_provider.dart';
import '../../../services/openalias/open_alias_service.dart';
import '../../../services/spark_names_service.dart';
import '../../../utilities/address_utils.dart';
import '../../../utilities/amount/amount.dart';
import '../../../utilities/amount/amount_formatter.dart';
import '../../../utilities/clipboard_interface.dart';
import '../../../utilities/logger.dart';
import '../../../utilities/text_formatters.dart';
import '../../../wallets/crypto_currency/crypto_currency.dart';
import '../../../wallets/wallet/intermediate/zcash_send.dart';
import '../../../widgets/dialogs/firo_exchange_address_dialog.dart';
import '../frost_ms/recipient.dart';
import '../sub_widgets/multi_recipient.dart';

mixin CoinSendAddress<T extends ConsumerStatefulWidget> on ConsumerState<T> {
  String get walletId;
  CryptoCurrency get coin;
  bool get isPaynymSend;

  TextEditingController get sendToController;
  TextEditingController get cryptoAmountController;
  TextEditingController get memoController;
  ClipboardInterface get clipboard;

  /// [note] is the message of the payment request the address comes from, or
  /// the label of a request for one recipient.
  void applyRequestNote(String? note);
  String get applyRequestErrorLog;

  /// Called when the form itself changes the amount to send.
  void syncFeeAmount(Amount? amount) {}

  // An amount from a payment request stays exact, even if the field
  // already showed that amount from a tap on Send all.
  bool zcashSendAll = false;

  Amount? _sendAmount;
  Amount? get sendAmount => _sendAmount;
  bool get _hasAmount => _sendAmount != null && _sendAmount! > Amount.zero;

  set sendAmount(Amount? value) {
    final hadAmount = _hasAmount;
    if (value != _sendAmount) {
      _isRequestAmount = false;
      zcashSendAll = false;
    }
    _sendAmount = value;
    // Preview only needs to know whether the amount is positive.
    if (hadAmount != _hasAmount) setState(() {});
  }

  String? _addressValue;
  OpenAliasResolved? resolvedAlias;

  /// Why the payment request in the address field is not used.
  String? requestRefusal;

  /// The Solana Pay references of the payment request applied.
  List<String> requestReferences = const [];

  /// The OP_RETURN data of the payment request applied.
  String? get opReturnData => _opReturnData;
  String? _opReturnData;

  /// The addresses a Zcash send pays, which its fee depends on.
  List<String>? get zcashRecipients => _zcashRecipients;
  List<String>? _zcashRecipients;

  String? get sendToAddress => _addressValue;

  // Clearing and retyping an alias passes through other text, which drops the
  // lookup, so the alias is looked up again.
  set sendToAddress(String? value) {
    _addressValue = value;
    if (openAliasKey(value ?? "") != resolvedAlias?.alias) resolvedAlias = null;
  }

  late final bool hasOptionalMemo =
      coin is Stellar || coin is Solana || coin is Zcash;

  String? get optionalMemo => hasOptionalMemo && memoController.text.isNotEmpty
      ? memoController.text
      : null;

  /// The bytes a memo holds at most: a Spark memo as in Firo-QT, without
  /// control characters, a Stellar text memo, and a Zcash memo.
  late final int? memoBytes = switch (coin) {
    Firo() => 31,
    Stellar() => 28,
    Zcash() => zcashMemoMaxBytes,
    _ => null,
  };
  static final _controlCharacters = RegExp(r"[\x00-\x1F\x7F]");

  /// [memo] without what the memo of this coin cannot hold.
  String sanitizedMemo(String memo) =>
      coin is Firo ? memo.replaceAll(_controlCharacters, "") : memo;

  late final memoFormatters = <TextInputFormatter>[
    if (coin is Firo) FilteringTextInputFormatter.deny(_controlCharacters),
    if (memoBytes case final bytes?)
      Utf8ByteLengthLimitingTextInputFormatter(bytes),
  ];

  /// A memo set by a payment request or a paste can be longer than a typed
  /// one.
  bool get isMemoTooLong {
    final bytes = memoBytes;
    return bytes != null &&
        (coin is! Firo || isValidSparkAddress) &&
        utf8.encode(memoController.text).length > bytes;
  }

  String get memoTooLongMessage => "Memo exceeds the $memoBytes byte limit";

  /// A Zcash memo cannot go to a transparent address.
  bool get isMemoRefused =>
      _isTransparentZcashAddress && memoController.text.isNotEmpty;

  String get memoRefusal => zcashTransparentMemoRefusal;

  /// A Zcash memo goes with a single recipient, so the memo field is hidden
  /// while the send has several, and emptied when it comes to have them.
  bool get hidesMemo => coin is Zcash && recipientIndexes != null;

  String? _requestMemo;

  /// Whether [sendAmount] is the one a payment request asked for, and not one
  /// the user entered. It stays when the address is cleared or typed over, but
  /// another request does not take it.
  bool _isRequestAmount = false;

  /// The [pRecipient] index of each recipient's form while sending to more
  /// than one recipient, otherwise null.
  List<int>? recipientIndexes;
  int _greatestRecipientIndex = 0;

  late bool isValidAddress = isPaynymSend;
  bool isValidSparkAddress = false;
  bool _isExchangeAddress = false;
  bool _isTransparentZcashAddress = false;

  bool _isFiroExWarningDisplayed = false;

  late final bool supportsMultiRecipient = ref
      .read(pWallets)
      .getWallet(walletId)
      .supportsMultiRecipient;

  RecipientId _recipientId(int index) => (walletId: walletId, index: index);

  /// The recipients while sending to more than one, otherwise null.
  List<RecipientData>? get multiRecipients => recipientIndexes
      ?.map(
        (index) =>
            ref.read(pRecipient(_recipientId(index))) ??
            (address: "", amount: null, label: null),
      )
      .toList();

  /// Applies a payment request for several recipients scanned, pasted, or
  /// typed into the address field.
  void _applyMultiRecipientRequest(PaymentUriData paymentData) {
    final recipients = parseUriRecipients(paymentData, coin);
    if (recipients == null) {
      // A form left filled would send its earlier address and amount.
      clearAddress();
      cryptoAmountController.text = "";
      syncFeeAmount(null);
      _warnOfInvalidAmounts();
      return;
    }

    applyRequestNote(paymentData.message);
    _setOpReturnData(null);
    _setMultiRecipients(recipients, areRequestAmounts: true);
  }

  /// Offers to replace the recipients with those of a payment request for
  /// several recipients scanned or pasted into one recipient's form.
  Future<void> replaceMultiRecipients(PaymentUriData paymentData) async {
    final recipients = parseUriRecipients(paymentData, coin);
    if (recipients == null) {
      _warnOfInvalidAmounts();
      return;
    }

    final replace = await confirmReplaceRecipients(
      context,
      count: recipients.length,
    );
    if (!replace || !mounted) {
      return;
    }

    applyRequestNote(paymentData.message);
    _setMultiRecipients(recipients, areRequestAmounts: true);
  }

  void _warnOfInvalidAmounts() => showFloatingFlushBar(
    type: FlushBarType.warning,
    message: "Invalid payment request amounts",
    context: context,
  );

  OpenAliasResolved? get currentAlias {
    final resolved = resolvedAlias;
    return resolved != null &&
            resolved.alias == openAliasKey(sendToAddress ?? "") &&
            ref.read(pOpenAliasService).isCurrent(resolved)
        ? resolved
        : null;
  }

  void addRecipientTapped() {
    final address = currentAlias?.address ?? sendToAddress ?? "";
    _setMultiRecipients([
      (address: address, amount: sendAmount, label: null),
      (address: "", amount: null, label: null),
    ], areRequestAmounts: _isRequestAmount);
  }

  /// Replaces the address field, or any recipient forms, with a form for each
  /// of [recipients].
  void _setMultiRecipients(
    List<RecipientData> recipients, {
    required bool areRequestAmounts,
  }) {
    _clearRecipientForms();
    recipientIndexes = [
      for (final recipient in recipients)
        _newRecipientForm(recipient, isRequestAmount: areRequestAmounts),
    ];
    sendToAddress = null;
    sendToController.text = "";
    if (hidesMemo) {
      memoController.clear();
      _requestMemo = null;
    }
    setState(() {});
    multiRecipientsChanged();
  }

  int _newRecipientForm(
    RecipientData? recipient, {
    bool isRequestAmount = false,
  }) {
    final index = ++_greatestRecipientIndex;
    final id = _recipientId(index);
    ref.read(pRecipient(id).notifier).state = recipient;
    ref.read(pIsRequestAmount(id).notifier).state = isRequestAmount;
    return index;
  }

  void _clearRecipientForms() {
    for (final index in recipientIndexes ?? const <int>[]) {
      ref.read(pRecipient(_recipientId(index)).notifier).state = null;
    }
    recipientIndexes = null;
  }

  void addRecipientForm() {
    setState(() {
      recipientIndexes!.add(_newRecipientForm(null));
    });
    multiRecipientsChanged();
  }

  void removeRecipientForm(int index) {
    ref.read(pRecipient(_recipientId(index)).notifier).state = null;
    recipientIndexes!.remove(index);

    if (recipientIndexes!.length == 1) {
      // Back to the form for a single recipient.
      final recipient = multiRecipients!.single;
      final isRequestAmount = ref.read(
        pIsRequestAmount(_recipientId(recipientIndexes!.single)),
      );
      _clearRecipientForms();
      sendToAddress = recipient.address;
      sendToController.text = recipient.address;
      _showAmount(recipient.amount, isRequestAmount: isRequestAmount);
      syncFeeAmount(recipient.amount);
      setAddressValidity(recipient.address);
    } else {
      setState(() {});
      multiRecipientsChanged();
    }
  }

  /// Shows the total of the recipients' amounts as the amount to send.
  void multiRecipientsChanged() {
    final recipients = multiRecipients!;
    _setZcashRecipients([
      for (final recipient in recipients) recipient.address,
    ]);
    _showAmount(recipients.total);
    final isValid = recipients.isValidFor(coin);
    // Runs at each key press of a recipient form.
    if (isValid != isValidAddress) {
      setState(() => isValidAddress = isValid);
    }
  }

  void _showAmount(Amount? amount, {bool isRequestAmount = false}) {
    cryptoAmountController.text = amount == null
        ? ""
        : ref.read(pAmountFormatter(coin)).formatEditable(amount);
    sendAmount = amount;
    zcashSendAll = false;
    _isRequestAmount = isRequestAmount;
  }

  void _applyRequest(PaymentUriData paymentData) {
    try {
      if (paymentData.isMultiRecipient) {
        _applyMultiRecipientRequest(paymentData);
        return;
      }

      final address = _strippedAddress(paymentData.address);
      sendToAddress = address;
      setAddressValidity(address);

      applyRequestNote(paymentData.message ?? paymentData.label);

      // firo-qt treats message as the spark memo when paying a spark address
      _applyRequestMemo(_memoOf(paymentData));
      requestReferences = paymentData.references;

      if (paymentData.hasAmount) {
        final amount = paymentData.amountFor(coin.fractionDigits);
        _showAmount(amount, isRequestAmount: true);
        syncFeeAmount(amount);
      } else if (_isRequestAmount) {
        _showAmount(null);
        syncFeeAmount(null);
      }

      // Extract OP_RETURN data if present (for Rosen Bridge and other protocols)
      final opReturn = paymentData.additionalParams['op_return'];
      _setOpReturnData(opReturn);
      if (opReturn != null) {
        Logging.instance.i(
          "Extracted OP_RETURN data from URI, length: ${opReturn.length ~/ 2} bytes",
        );
      }

      sendToController.text = address;
    } catch (e, s) {
      Logging.instance.e(applyRequestErrorLog, error: e, stackTrace: s);
    }
  }

  bool get _shouldStripAddresses =>
      coin is Epiccash || coin is Mimblewimblecoin;

  final _addressKeyPresses = KeyPressFormatter();

  late final addressFormatters = [
    _addressKeyPresses,
    if (_shouldStripAddresses)
      TextInputFormatter.withFunction(
        (_, typed) => keptPart(typed, _strippedAddress(typed.text.trim())),
      ),
  ];

  /// The address may be pasted as a link.
  String _strippedAddress(String address) => _shouldStripAddresses
      ? AddressUtils().formatEpicCashAddress(address)
      : address;

  PaymentUriData? _requestIn(String text, {bool isTyped = false}) {
    final read = AddressUtils.readPaymentRequest(
      coin,
      text,
      decimals: coin.fractionDigits,
      allowMultipleRecipients: supportsMultiRecipient,
      isTyped: isTyped,
    );
    requestRefusal = read.refusal;
    return read.request;
  }

  Future<void> pasteAddress() async {
    final ClipboardData? data = await clipboard.getData(Clipboard.kTextPlain);
    if (data?.text != null && data!.text!.isNotEmpty) {
      await applyAddressInput(data.text!);
    }
  }

  Future<void> applyAddressInput(String text) async {
    // Recipient forms may have taken the place of the address field while
    // the clipboard was read.
    if (recipientIndexes != null) {
      return;
    }
    final request = _requestIn(text);
    if (request != null) {
      _applyRequest(request);
    } else {
      final address = _strippedAddress(AddressUtils.firstLine(text));
      sendToController.text = address;
      await _useAddress(address);
    }
  }

  Future<void> applyTypedAddress(String text) async {
    // Only a paste brings a line break.
    if (text.contains("\n")) {
      return applyAddressInput(text);
    }
    final request = _requestIn(
      text,
      isTyped: _addressKeyPresses.isLastEditKeyPress,
    );
    if (request != null) {
      _applyRequest(request);
    } else {
      await _useAddress(text.trim());
    }
  }

  Future<void> _useAddress(String content) async {
    if (content != sendToAddress) {
      dropPaymentRequest();
    }
    final address = await _resolveSparkName(content);
    sendToAddress = address;
    setAddressValidity(address);
  }

  void clearAddress() {
    _clearRecipientForms();
    requestRefusal = null;
    sendToController.text = "";
    sendToAddress = "";
    dropPaymentRequest();
    setAddressValidity("");
  }

  void dropPaymentRequest() {
    requestReferences = const [];
    _setOpReturnData(null);
    applyRequestNote(null);
    _dropRequestMemo();
  }

  /// The memo [request] asks to send, which the memo field shows.
  String? _memoOf(PaymentUriData request) {
    if (coin is Firo) {
      // firo-qt treats message as the spark memo when paying a spark address
      final message = request.message;
      return isValidSparkAddress && message != null
          ? sanitizedMemo(message)
          : null;
    }
    if (coin is Zcash) {
      // A ZIP 321 request's memo is the memo of its payment, so a request
      // without one empties the field.
      return request.memo ?? "";
    }
    final memo = request.additionalParams["memo"];
    return hasOptionalMemo && memo != null && memo.isNotEmpty ? memo : null;
  }

  void _applyRequestMemo(String? memo) {
    if (memo == null) {
      _dropRequestMemo();
      return;
    }
    memoController.text = memo;
    _requestMemo = memo;
  }

  void _dropRequestMemo() {
    if (memoController.text == _requestMemo) {
      memoController.text = "";
    }
    _requestMemo = null;
  }

  void _setOpReturnData(String? data) {
    if (mounted && data != _opReturnData) {
      setState(() => _opReturnData = data);
    }
  }

  void setAddressValidity(String address) {
    final coin = this.coin;
    if (isPaynymSend) {
      isValidAddress = true;
    } else {
      isValidAddress =
          coin.validateAddress(address) ||
          (coin.openAliasApplication != null && isOpenAlias(address));

      if (coin is Firo) {
        // validateAddress accepts Spark and exchange addresses too, so the two
        // checks run on an address it accepts.
        isValidSparkAddress =
            isValidAddress && coin.validateSparkAddress(address);
        _isExchangeAddress = isValidAddress && coin.isExchangeAddress(address);
        warnOfExchangeAddress();
      }
      if (coin is Zcash) {
        _isTransparentZcashAddress = switch (coin.getAddressType(address)) {
          AddressType.p2pkh || AddressType.p2sh => true,
          _ => false,
        };
      }
    }
    _setZcashRecipients([address]);
    setState(() {});
  }

  /// The fee estimate of a Zcash send depends on its recipients.
  void _setZcashRecipients(List<String> addresses) {
    if (coin is Zcash && mounted && !listEquals(_zcashRecipients, addresses)) {
      setState(() => _zcashRecipients = addresses);
    }
  }

  bool watchIsAddressInvalid() {
    final address = sendToAddress;
    // An MWC/Epic slatepack takes any address text.
    // TODO: Validate the address of an encrypted slatepack.
    return address != null &&
        address.isNotEmpty &&
        !ref.watch(pIsSlatepack(walletId)) &&
        !isValidAddress;
  }

  bool _watchIsPrivateFiro() =>
      coin is Firo &&
      ref.watch(publicPrivateBalanceStateProvider) == BalanceType.private;

  /// The public balance of Firo sends the OP_RETURN data of a payment request.
  bool watchIsOpReturnRefused() {
    if (_opReturnData == null) {
      return false;
    }
    return coin is! Firo || _watchIsPrivateFiro() || isValidSparkAddress;
  }

  String get opReturnRefusal {
    if (coin is! Firo) {
      return "The OP_RETURN data of this payment request cannot be sent from "
          "this wallet.";
    }
    if (isValidSparkAddress) {
      return "Bridge data detected but a payment to a Spark address cannot "
          "carry OP_RETURN data.";
    }
    return "Bridge data detected but Spark (private) transactions cannot carry "
        "OP_RETURN data. Switch to public balance to complete the bridge "
        "transaction.";
  }

  bool watchIsPreviewEnabled() {
    final isPrivateFiro = _watchIsPrivateFiro();

    if (watchIsOpReturnRefused() || isMemoTooLong || isMemoRefused) {
      return false;
    }
    if (ref.watch(pIsSlatepack(walletId))) {
      return _hasAmount;
    }
    return isValidAddress &&
        _hasAmount &&
        !(isPrivateFiro && _isExchangeAddress);
  }

  void warnOfExchangeAddress() {
    if (ref.read(publicPrivateBalanceStateProvider) == BalanceType.private &&
        _isExchangeAddress &&
        !_isFiroExWarningDisplayed) {
      _isFiroExWarningDisplayed = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          showFiroExchangeAddressWarning(
            context,
            () => _isFiroExWarningDisplayed = false,
          );
        }
      });
    }
  }

  Future<String> _resolveSparkName(String content) async =>
      (coin is Firo
          ? await SparkNamesService.getAddressFor(
              content,
              network: coin.network,
            )
          : null) ??
      content;
}

mixin TokenSendAddress<T extends ConsumerStatefulWidget> on ConsumerState<T> {
  CryptoCurrency get coin;
  ClipboardInterface get clipboard;
  TextEditingController get sendToController;
  TextEditingController get cryptoAmountController;
  Amount? get amountToSend;

  /// Null while the token wallet is not loaded.
  int? get tokenDecimals;

  /// The contract or mint of the token, and its symbol.
  String get tokenAddress;
  String get tokenSymbol;

  /// The memo field of a view that sends a memo with the token.
  TextEditingController? get memoController => null;

  String? _requestMemo;

  /// Shows [amount] as the amount to send, or none for the amount of a payment
  /// request that cannot be read.
  void showRequestAmount(Amount? amount);

  /// [note] is the message of a payment request, or else its label, and null
  /// for an address set without a request.
  void applyRequestNote(String? note);

  bool addressToggleFlag = false;
  String? address;

  /// Why the payment request in the address field is not used.
  String? requestRefusal;

  /// The Solana Pay references of the payment request applied.
  List<String> requestReferences = const [];

  bool _isValid(String? address) => coin.validateAddress(address ?? "");

  Future<void> pasteAddress() async {
    final ClipboardData? data = await clipboard.getData(Clipboard.kTextPlain);
    if (data?.text != null && data!.text!.isNotEmpty) {
      if (!_applyRequestIn(data.text!)) {
        _useFirstLine(data.text!);
      }
    }
  }

  Future<void> scanAddress() async {
    if (FocusScope.of(context).hasFocus) {
      FocusScope.of(context).unfocus();
      await Future<void>.delayed(const Duration(milliseconds: 75));
    }
    if (!mounted) return;
    final scanned = await ref.read(pBarcodeScanner).scan(context: context);
    final content = scanned.rawContent;
    if (!mounted || content == null) return;
    if (!_applyRequestIn(content)) {
      // now check for non standard encoded basic address
      _useFirstLine(content);
    }
  }

  bool _applyRequestIn(String text, {bool isTyped = false}) {
    final read = AddressUtils.readPaymentRequest(
      coin,
      text,
      token: tokenAddress,
      tokenSymbol: tokenSymbol,
      decimals: tokenDecimals,
      isTyped: isTyped,
    );
    requestRefusal = read.refusal;
    final request = read.request;
    // The memo a request asks to send is refused where none can be sent.
    final memo = request?.additionalParams["memo"];
    if (memo != null && memo.isNotEmpty && memoController == null) {
      requestRefusal =
          "This payment request has a memo, which cannot be sent from here";
      return false;
    }
    if (request == null) {
      return false;
    }
    requestReferences = request.references;
    _applyRequestMemo(memo);
    final address = request.address.trim();
    this.address = address;
    sendToController.text = address;
    applyRequestNote(request.message ?? request.label);
    if (request.hasAmount) {
      final decimals = tokenDecimals;
      if (decimals != null) {
        showRequestAmount(request.amountFor(decimals));
      }
    }
    updatePreviewButtonState();
    setState(() => addressToggleFlag = sendToController.text.isNotEmpty);
    return true;
  }

  /// Shows [memo] in the memo field, or drops the memo a request set there.
  void _applyRequestMemo(String? memo) {
    final field = memoController;
    if (field == null) {
      return;
    }
    if (memo == null || memo.isEmpty) {
      if (field.text == _requestMemo) {
        field.text = "";
      }
      _requestMemo = null;
      return;
    }
    field.text = memo;
    _requestMemo = memo;
  }

  void _useFirstLine(String text) {
    _dropRequestData();
    final content = AddressUtils.firstLine(text);
    sendToController.text = content;
    address = content;
    updatePreviewButtonState();
    setState(() => addressToggleFlag = sendToController.text.isNotEmpty);
  }

  void onAddressChanged(String text) {
    // A payment request may be typed or pasted from the keyboard.
    if (_applyRequestIn(text, isTyped: true)) {
      return;
    }
    // A field of several lines takes the line breaks of a paste.
    if (text.contains("\n")) {
      _useFirstLine(text);
      return;
    }
    _dropRequestData();
    address = text.trim();
    updatePreviewButtonState();
    setState(() => addressToggleFlag = text.isNotEmpty);
  }

  /// Drops what a payment request set, for an address set without one.
  void dropPaymentRequest() {
    requestRefusal = null;
    _dropRequestData();
  }

  void _dropRequestData() {
    requestReferences = const [];
    _applyRequestMemo(null);
    applyRequestNote(null);
  }

  void clearAddress() {
    dropPaymentRequest();
    sendToController.text = "";
    address = "";
    updatePreviewButtonState();
    setState(() => addressToggleFlag = false);
  }

  bool get isAddressInvalid {
    final address = this.address;
    return address != null && address.isNotEmpty && !_isValid(address);
  }

  void updatePreviewButtonState() {
    final amount = amountToSend;
    ref.read(previewTokenTxButtonStateProvider.state).state =
        _isValid(address) && amount != null && amount > Amount.zero;
  }
}
