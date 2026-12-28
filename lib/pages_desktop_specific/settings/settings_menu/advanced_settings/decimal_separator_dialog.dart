import 'package:flutter/material.dart';

import '../../../../pages/settings_views/global_settings_view/advanced_views/decimal_separator_select_sheet.dart';
import '../../../../utilities/text_styles.dart';
import '../../../../widgets/desktop/desktop_dialog.dart';
import '../../../../widgets/desktop/desktop_dialog_close_button.dart';

/// The decimal separator setting on desktop.
class DecimalSeparatorDialog extends StatelessWidget {
  const DecimalSeparatorDialog({super.key});

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) => DesktopDialog(
        maxHeight: constraints.maxHeight,
        maxWidth: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Flexible(
                    child: Padding(
                      padding: const EdgeInsets.all(32),
                      child: Text(
                        "Decimal separator",
                        style: STextStyles.desktopH3(context),
                      ),
                    ),
                  ),
                  const DesktopDialogCloseButton(),
                ],
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(32, 0, 32, 32),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      "The character between the whole number and the decimals "
                      "of every amount.",
                      style: STextStyles.desktopTextExtraExtraSmall(context),
                    ),
                    const SizedBox(height: 16),
                    DecimalSeparatorOptions(
                      onChosen: () => Navigator.of(context).pop(),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
