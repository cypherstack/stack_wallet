import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../providers/providers.dart';
import '../../../themes/stack_colors.dart';
import '../../../utilities/address_utils.dart';
import '../../../utilities/amount/amount.dart';
import '../../../utilities/amount/amount_field_relocalization.dart';
import '../../../utilities/amount/amount_formatter.dart';
import '../../../utilities/amount/amount_input_formatter.dart';
import '../../../utilities/amount/amount_parser.dart';
import '../../../utilities/amount/amount_unit.dart';
import '../../../utilities/constants.dart';
import '../../../utilities/text_formatters.dart';
import '../../../utilities/text_styles.dart';
import '../../../wallets/crypto_currency/crypto_currency.dart';
import '../../../widgets/amount_keypad/amount_keypad_host.dart';
import '../../../widgets/custom_buttons/blue_text_button.dart';
import '../../../widgets/icon_widgets/clipboard_icon.dart';
import '../../../widgets/icon_widgets/qrcode_icon.dart';
import '../../../widgets/icon_widgets/x_icon.dart';
import '../../../widgets/invalid_address_text.dart';
import '../../../widgets/rounded_container.dart';
import '../../../widgets/stack_text_field.dart';
import '../../../widgets/textfield_icon_button.dart';

// final _pPrice = Provider.family<Decimal, Coin>((ref, coin) {
//   return ref.watch(
//     priceAnd24hChangeNotifierProvider
//         .select((value) => value.getPrice(coin).item1),
//   );
// });

/// A recipient entered on a send screen. [label] is a payment request's
/// name for [address].
typedef RecipientData = ({String address, Amount? amount, String? label});

/// A recipient form: the sending wallet and the form's index on its screen.
typedef RecipientId = ({String walletId, int index});

final pRecipient = StateProvider.family<RecipientData?, RecipientId>(
  (ref, id) => null,
);

/// Whether a recipient's amount is the one a payment request asked for, and not
/// one the user entered.
final pIsRequestAmount = StateProvider.family<bool, RecipientId>(
  (ref, id) => false,
);

class Recipient extends ConsumerStatefulWidget {
  const Recipient({
    super.key,
    required this.walletId,
    required this.index,
    required this.displayNumber,
    required this.coin,
    this.remove,
    this.onChanged,
    required this.addAnotherRecipientTapped,
    required this.sendAllTapped,
    this.onMultiRecipientUri,
    this.onMessage,
  });

  final String walletId;
  final int index;
  final int displayNumber;
  final CryptoCurrency coin;

  final VoidCallback? remove;
  final VoidCallback? onChanged;
  final VoidCallback addAnotherRecipientTapped;
  final String Function() sendAllTapped;

  /// Called with a scanned or pasted payment request for several recipients,
  /// which are rejected if this is null.
  final void Function(PaymentUriData paymentData)? onMultiRecipientUri;

  /// Called with the message of a scanned or pasted payment request for this
  /// recipient alone, which otherwise goes unused.
  final void Function(String message)? onMessage;

  @override
  ConsumerState<Recipient> createState() => _RecipientState();
}

class _RecipientState extends ConsumerState<Recipient> {
  late final TextEditingController addressController, amountController;
  late final FocusNode addressFocusNode, amountFocusNode;

  /// Why the payment request in the address field is not used.
  String? _requestRefusal;

  bool _addressIsEmpty = true;
  bool _cryptoAmountChangeLock = false;
  final _addressKeyPresses = KeyPressFormatter();

  bool get isSingle => widget.remove == null;

  RecipientId get _id => (walletId: widget.walletId, index: widget.index);

  Amount? _parseAmount() => AmountParser.tryParseEditable(
    amountController.text,
    locale: ref.read(localeServiceChangeNotifierProvider).locale,
    unit: ref.read(pAmountUnit(widget.coin)),
    coin: widget.coin,
  );

  void _updateAmountDisplay(VoidCallback update) {
    final wasLocked = _cryptoAmountChangeLock;
    _cryptoAmountChangeLock = true;
    try {
      update();
    } finally {
      _cryptoAmountChangeLock = wasLocked;
    }
  }

  void _updateRecipientData({String? label, bool replaceLabel = false}) {
    final address = addressController.text.trim();
    final amount = _parseAmount();
    final previous = ref.read(pRecipient(_id));
    if (previous?.amount != amount) {
      ref.read(pIsRequestAmount(_id).notifier).state = false;
    }

    ref.read(pRecipient(_id).notifier).state = (
      address: address,
      amount: amount,
      // Importing a new request replaces its name, including an absent one.
      // Ordinary edits keep the name only while the address stays the same.
      label: replaceLabel
          ? label
          : (previous?.address == address ? previous?.label : null),
    );
    widget.onChanged?.call();
  }

  /// Fills in the address, and any amount and name, from scanned, pasted, or
  /// typed [input], which may be a payment request.
  void _applyAddressInput(String input, {bool isTyped = false}) {
    final read = AddressUtils.readPaymentRequest(
      widget.coin,
      input,
      decimals: widget.coin.fractionDigits,
      allowMultipleRecipients: widget.onMultiRecipientUri != null,
      isTyped: isTyped,
    );
    _requestRefusal = read.refusal;
    var paymentData = read.request;
    // A recipient of several, or of a FROST payment, sends no OP_RETURN data.
    if (paymentData?.additionalParams["op_return"] != null) {
      _requestRefusal =
          "The OP_RETURN data of this payment request cannot be sent from "
          "here";
      paymentData = null;
    }
    // A Zcash memo goes with a single recipient, and this form is one of
    // several.
    if (widget.coin is Zcash && !isSingle && paymentData?.memo != null) {
      _requestRefusal =
          "This payment request has a memo, which cannot be sent to one of "
          "several recipients";
      paymentData = null;
    }

    if (paymentData != null) {
      if (paymentData.isMultiRecipient) {
        // Keep this recipient as it was, and let the screen offer to replace
        // every recipient with the request's.
        addressController.text = ref.read(pRecipient(_id))?.address ?? "";
        setState(() {
          _addressIsEmpty = addressController.text.isEmpty;
        });
        widget.onMultiRecipientUri!(paymentData);
        return;
      }

      addressController.text = paymentData.address.trim();

      final isRequestAmount = ref.read(pIsRequestAmount(_id).notifier);
      if (paymentData.hasAmount) {
        final amount = paymentData.amountFor(widget.coin.fractionDigits);
        if (amount != null) {
          amountController.text = ref
              .read(pAmountFormatter(widget.coin))
              .formatEditable(amount);
        } else {
          amountController.clear();
        }
        isRequestAmount.state = true;
      } else if (isRequestAmount.state) {
        // The amount of an earlier request is not this one's.
        amountController.clear();
      }

      setState(() {
        _addressIsEmpty = addressController.text.isEmpty;
      });
      final label = paymentData.label?.trim();
      _updateRecipientData(
        label: label == null || label.isEmpty ? null : label,
        replaceLabel: true,
      );
      if (paymentData.message != null) {
        widget.onMessage?.call(paymentData.message!);
      }
    } else {
      final address = AddressUtils.firstLine(input);
      if (addressController.text != address) {
        addressController.text = address;
      }

      setState(() {
        _addressIsEmpty = addressController.text.isEmpty;
      });
      _updateRecipientData();
    }
  }

  void _cryptoAmountChanged() async {
    if (!_cryptoAmountChangeLock) {
      Amount? cryptoAmount = _parseAmount();
      if (cryptoAmount != null) {
        if (ref.read(pRecipient(_id))?.amount != null &&
            ref.read(pRecipient(_id))?.amount == cryptoAmount) {
          return;
        }

        // final price = ref.read(_pPrice(widget.coin));
        //
        // if (price > Decimal.zero) {
        //   baseController.text = (cryptoAmount.decimal * price)
        //       .toAmount(
        //         fractionDigits: 2,
        //       )
        //       .fiatString(
        //         locale: ref.read(localeServiceChangeNotifierProvider).locale,
        //       );
        // }
      } else {
        cryptoAmount = null;
        // baseController.text = "";
      }

      _updateRecipientData();
    }
  }

  void _onQrTapped() async {
    if (FocusScope.of(context).hasFocus) {
      FocusScope.of(context).unfocus();
      await Future<void>.delayed(const Duration(milliseconds: 75));
    }
    if (!mounted) return;

    final qrResult = await ref.read(pBarcodeScanner).scan(context: context);

    if (qrResult.rawContent == null || !mounted) return;

    _applyAddressInput(qrResult.rawContent!);
  }

  @override
  void initState() {
    addressController = TextEditingController();
    amountController = TextEditingController();
    // baseController = TextEditingController();

    final amount = ref.read(pRecipient(_id))?.amount;
    if (amount != null) {
      amountController.text = ref
          .read(pAmountFormatter(widget.coin))
          .formatEditable(amount);
    }
    addressController.text = ref.read(pRecipient(_id))?.address ?? "";

    _addressIsEmpty = addressController.text.isEmpty;

    addressFocusNode = FocusNode();
    amountFocusNode = FocusNode();
    // baseFocusNode = FocusNode();

    amountController.addListener(_cryptoAmountChanged);

    super.initState();
  }

  @override
  void dispose() {
    amountController.removeListener(_cryptoAmountChanged);

    addressController.dispose();
    amountController.dispose();
    // baseController.dispose();

    addressFocusNode.dispose();
    amountFocusNode.dispose();
    // baseFocusNode.dispose();

    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final String locale = ref.watch(
      localeServiceChangeNotifierProvider.select((value) => value.locale),
    );
    listenForAmountRelocalization(
      ref.listen,
      controllers: [amountController],
      updateControllers: _updateAmountDisplay,
    );
    // Keep the amount, rather than the number typed, when the unit changes.
    ref.listen<AmountFormatter>(pAmountFormatter(widget.coin), (
      previous,
      next,
    ) {
      final amount = ref.read(pRecipient(_id))?.amount;
      if (previous?.unit != next.unit && amount != null) {
        _updateAmountDisplay(() {
          amountController.text = next.formatEditable(amount);
        });
      }
    });

    final label = ref.watch(pRecipient(_id).select((e) => e?.label));
    final address = addressController.text.trim();

    return RoundedContainer(
      color: Colors.transparent,
      padding: const EdgeInsets.all(0),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                child: Text(
                  isSingle ? "Send to" : "Recipient ${widget.displayNumber}",
                  style: STextStyles.smallMed12(context),
                  textAlign: TextAlign.left,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              CustomTextButton(
                text: isSingle ? "Add another recipient" : "Remove",
                onTap: isSingle
                    ? widget.addAnotherRecipientTapped
                    : widget.remove,
              ),
            ],
          ),
          if (label != null) ...[
            const SizedBox(height: 4),
            PaymentRequestName(label),
          ],
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(
              Constants.size.circularBorderRadius,
            ),
            child: TextField(
              key: const Key("sendViewAddressFieldKey"),
              // A paste keeps its line breaks: its first line is read.
              minLines: 1,
              maxLines: 5,
              keyboardType: TextInputType.text,
              textInputAction: TextInputAction.done,
              controller: addressController,
              readOnly: false,
              autocorrect: false,
              enableSuggestions: false,
              focusNode: addressFocusNode,
              style: STextStyles.field(context),
              inputFormatters: [_addressKeyPresses],
              onChanged: (newValue) {
                final input = newValue.trim();
                final isKeyPress = _addressKeyPresses.isLastEditKeyPress;
                // Applying trims the field, so a key press is applied once a
                // `:` makes a request possible.
                if (!isKeyPress || input.contains(':')) {
                  _applyAddressInput(input, isTyped: isKeyPress);
                  return;
                }
                _requestRefusal = null;
                _updateRecipientData();
                setState(() {
                  _addressIsEmpty = addressController.text.isEmpty;
                });
              },
              decoration:
                  standardInputDecoration(
                    "Enter ${widget.coin.ticker} address",
                    addressFocusNode,
                    context,
                  ).copyWith(
                    contentPadding: const EdgeInsets.only(
                      left: 16,
                      top: 6,
                      bottom: 8,
                      right: 5,
                    ),
                    suffixIcon: Padding(
                      padding: _addressIsEmpty
                          ? const EdgeInsets.only(right: 8)
                          : const EdgeInsets.only(right: 0),
                      child: UnconstrainedBox(
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceAround,
                          children: [
                            !_addressIsEmpty
                                ? TextFieldIconButton(
                                    semanticsLabel: "Clear Button. Clears The Address Field Input.",
                                    key: const Key(
                                      "sendViewClearAddressFieldButtonKey",
                                    ),
                                    onTap: () {
                                      addressController.text = "";

                                      setState(() {
                                        _addressIsEmpty = true;
                                      });

                                      _updateRecipientData();
                                    },
                                    child: const XIcon(),
                                  )
                                : TextFieldIconButton(
                                    semanticsLabel: "Paste Button. Pastes From Clipboard To Address Field Input.",
                                    key: const Key(
                                      "sendViewPasteAddressFieldButtonKey",
                                    ),
                                    onTap: () async {
                                      final ClipboardData? data = await ref
                                          .read(pClipboard)
                                          .getData(Clipboard.kTextPlain);
                                      if (!mounted) return;
                                      if (data?.text != null &&
                                          data!.text!.isNotEmpty) {
                                        _applyAddressInput(data.text!);
                                      }
                                    },
                                    child: _addressIsEmpty
                                        ? const ClipboardIcon()
                                        : const XIcon(),
                                  ),
                            if (_addressIsEmpty)
                              TextFieldIconButton(
                                semanticsLabel:
                                    "Scan QR Button. "
                                    "Opens Camera For Scanning QR Code.",
                                key: const Key("sendViewScanQrButtonKey"),
                                onTap: _onQrTapped,
                                child: const QrCodeIcon(),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
            ),
          ),
          if (address.isNotEmpty && !widget.coin.validateAddress(address))
            InvalidAddressText(reason: _requestRefusal),
          SizedBox(height: isSingle ? 12 : 8),
          if (isSingle)
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  "Amount",
                  style: STextStyles.smallMed12(context),
                  textAlign: TextAlign.left,
                ),
                // disable send all since the frost tx creation logic isn't there (yet?)
                const Spacer(),
                // CustomTextButton(
                //   text: "Send all ${widget.coin.ticker}",
                //   onTap: () {
                //     amountController.text = widget.sendAllTapped();
                //     _cryptoAmountChanged();
                //   },
                // ),
              ],
            ),
          if (isSingle) const SizedBox(height: 8),
          TextField(
            autocorrect: false,
            enableSuggestions: false,
            style: STextStyles.smallMed14(context).copyWith(
              color: Theme.of(context).extension<StackColors>()!.textDark,
            ),
            key: const Key("amountInputFieldCryptoTextFieldKey"),
            controller: amountController,
            focusNode: amountFocusNode,
            onChanged: (_) {
              _updateRecipientData();
            },
            keyboardType: AmountKeypadHost.keyboardType,
            textAlign: TextAlign.right,
            inputFormatters: [
              AmountInputFormatter(
                controller: amountController,
                decimals: widget.coin.fractionDigits,
                unit: ref.watch(pAmountUnit(widget.coin)),
                locale: locale,
              ),
            ],
            decoration: InputDecoration(
              contentPadding: const EdgeInsets.only(top: 12, right: 12),
              hintText: "0",
              hintStyle: STextStyles.fieldLabel(context).copyWith(fontSize: 14),
              prefixIcon: FittedBox(
                fit: BoxFit.scaleDown,
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    ref
                        .watch(pAmountUnit(widget.coin))
                        .unitForCoin(widget.coin),
                    style: STextStyles.smallMed14(context).copyWith(
                      color: Theme.of(context)
                          .extension<StackColors>()!
                          .accentColorDark,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// A recipient's name from a payment request, attributed to the request so
/// it can't pass for a name the app, or the user, gave the address.
class PaymentRequestName extends StatelessWidget {
  const PaymentRequestName(this.name, {super.key, this.style});

  final String name;

  /// Defaults to [STextStyles.label].
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    // One line of plain text: a line break or a control character in the
    // name could otherwise put part of it where an app label would be.
    final shown = name
        .replaceAll(RegExp(r'[\s\p{Cc}\p{Cf}]+', unicode: true), ' ')
        .trim();
    return Text(
      "Name in payment request: \"$shown\"",
      style: style ?? STextStyles.label(context),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    );
  }
}
