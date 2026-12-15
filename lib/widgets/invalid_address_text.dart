import 'package:flutter/material.dart';

import '../themes/stack_colors.dart';
import '../utilities/address_utils.dart';
import '../utilities/text_styles.dart';

class InvalidAddressText extends StatelessWidget {
  const InvalidAddressText({super.key, this.reason});

  /// Why the text of the address field is not used, when it is a payment
  /// request this wallet cannot pay.
  final String? reason;

  @override
  Widget build(BuildContext context) =>
      FieldErrorText(reason ?? "Invalid address");
}

/// Why the payment request [read] into the field of [controller] is not used,
/// while the field still holds it, and otherwise [otherwise], if any.
class RefusedRequestText extends StatelessWidget {
  const RefusedRequestText({
    super.key,
    required this.controller,
    required this.read,
    this.otherwise,
  });

  final TextEditingController controller;
  final AddressRead? read;
  final String? otherwise;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: controller,
    builder: (context, value, _) {
      final message = value.text == read?.address
          ? read?.refusal ?? otherwise
          : otherwise;
      return message == null
          ? const SizedBox.shrink()
          : FieldErrorText(message);
    },
  );
}

/// [message] under the field above it.
class FieldErrorText extends StatelessWidget {
  const FieldErrorText(this.message, {super.key});

  final String message;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.topLeft,
      child: Padding(
        padding: const EdgeInsets.only(left: 12.0, top: 4.0),
        child: Text(
          message,
          textAlign: TextAlign.left,
          style: STextStyles.label(context).copyWith(
            color: Theme.of(context).extension<StackColors>()!.textError,
          ),
        ),
      ),
    );
  }
}
