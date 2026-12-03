import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../themes/stack_colors.dart';
import '../../utilities/amount/amount.dart';
import '../../utilities/amount/amount_formatter.dart';
import '../../utilities/text_styles.dart';
import '../../utilities/util.dart';
import '../../wallets/crypto_currency/crypto_currency.dart';
import '../../widgets/conditional_parent.dart';
import '../../widgets/desktop/primary_button.dart';
import '../../widgets/desktop/secondary_button.dart';
import '../../widgets/detail_item.dart';
import '../../widgets/rounded_container.dart';
import '../../widgets/rounded_white_container.dart';
import 'slatepack_popup.dart';

/// What an imported slatepack will do, with a button to go ahead. Pops true
/// when the user confirms.
class SlatepackSummaryDialog extends ConsumerWidget {
  const SlatepackSummaryDialog({
    super.key,
    required this.title,
    required this.coin,
    required this.actionLabel,
    this.amount,
    this.fee,
    this.warning,
    this.details = const [],
  });

  final String title;
  final CryptoCurrency coin;
  final String actionLabel;
  final Amount? amount;
  final Amount? fee;
  final String? warning;

  /// Extra label and value rows shown under the amount and fee.
  final List<(String, String)> details;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isDesktop = Util.isDesktop;
    final colors = Theme.of(context).extension<StackColors>()!;
    final formatter = ref.watch(pAmountFormatter(coin));

    final rows = <(String, String)>[
      if (amount != null) ("Amount", formatter.format(amount!)),
      if (fee != null) ("Fee", formatter.format(fee!)),
      ...details,
    ];

    return SlatepackPopupLayout(
      title: title,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (warning != null) ...[
            RoundedContainer(
              key: const Key("slatepackHistoryWarning"),
              color: colors.warningBackground,
              child: Text(
                warning!,
                style: STextStyles.smallMed14(context)
                    .copyWith(color: colors.warningForeground),
              ),
            ),
            const SizedBox(height: 16),
          ],
          if (rows.isNotEmpty)
            ConditionalParent(
              condition: isDesktop,
              builder: (child) => RoundedWhiteContainer(
                padding: EdgeInsets.zero,
                borderColor: colors.backgroundAppBar,
                child: child,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (int i = 0; i < rows.length; i++) ...[
                    if (i > 0) const DetailDivider(),
                    DetailItem(title: rows[i].$1, detail: rows[i].$2),
                  ],
                ],
              ),
            ),
          const SizedBox(height: 24),
          LayoutBuilder(
            builder: (context, constraints) {
              final scaledText = MediaQuery.textScalerOf(context).scale(16);
              final stackButtons =
                  constraints.maxWidth < 260 ||
                  (constraints.maxWidth < 340 && scaledText > 16);
              final cancel = SecondaryButton(
                label: "Cancel",
                buttonHeight: isDesktop ? ButtonHeight.l : null,
                onPressed: () => Navigator.of(context).pop(false),
              );
              final action = PrimaryButton(
                label: actionLabel,
                buttonHeight: isDesktop ? ButtonHeight.l : null,
                onPressed: () => Navigator.of(context).pop(true),
              );
              if (stackButtons) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [action, const SizedBox(height: 12), cancel],
                );
              }
              return Row(
                children: [
                  Expanded(child: cancel),
                  const SizedBox(width: 16),
                  Expanded(child: action),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}
