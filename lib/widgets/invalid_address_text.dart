import 'package:flutter/material.dart';

import '../themes/stack_colors.dart';
import '../utilities/text_styles.dart';

class InvalidAddressText extends StatelessWidget {
  const InvalidAddressText({super.key});

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.topLeft,
      child: Padding(
        padding: const EdgeInsets.only(left: 12.0, top: 4.0),
        child: Text(
          "Invalid address",
          textAlign: TextAlign.left,
          style: STextStyles.label(context).copyWith(
            color: Theme.of(context).extension<StackColors>()!.textError,
          ),
        ),
      ),
    );
  }
}
