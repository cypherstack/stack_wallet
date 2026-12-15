import 'package:flutter/material.dart';

import '../themes/stack_colors.dart';
import '../utilities/text_styles.dart';

class InvalidAddressText extends StatelessWidget {
  const InvalidAddressText({super.key, this.reason});

  /// Why the text of the address field is not used, when it is a payment
  /// request this wallet cannot pay.
  final String? reason;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.topLeft,
      child: Padding(
        padding: const EdgeInsets.only(left: 12.0, top: 4.0),
        child: Text(
          reason ?? "Invalid address",
          textAlign: TextAlign.left,
          style: STextStyles.label(context).copyWith(
            color: Theme.of(context).extension<StackColors>()!.textError,
          ),
        ),
      ),
    );
  }
}
