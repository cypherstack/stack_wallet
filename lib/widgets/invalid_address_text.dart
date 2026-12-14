import 'package:flutter/material.dart';

import '../themes/stack_colors.dart';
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
