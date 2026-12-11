import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../providers/global/locale_provider.dart';
import '../../../../providers/global/prefs_provider.dart';
import '../../../../themes/stack_colors.dart';
import '../../../../utilities/constants.dart';
import '../../../../utilities/text_styles.dart';
import '../../../../utilities/util.dart';

/// How the settings name a choice of [Prefs.decimalSeparator], given the
/// device's own separator.
String decimalSeparatorName(
  String? decimalSeparator,
  String deviceDecimalSeparator,
) => switch (decimalSeparator) {
  "." => "Period (.)",
  "," => "Comma (,)",
  _ => "System default ($deviceDecimalSeparator)",
};

/// The name of the decimal separator chosen in the settings.
String chosenDecimalSeparatorName(WidgetRef ref) => decimalSeparatorName(
  ref.watch(prefsChangeNotifierProvider.select((p) => p.decimalSeparator)),
  ref.watch(
    localeServiceChangeNotifierProvider.select((l) => l.deviceDecimalSeparator),
  ),
);

/// The decimal separators the settings offer, the chosen one marked.
class DecimalSeparatorOptions extends ConsumerWidget {
  const DecimalSeparatorOptions({super.key, this.onChosen});

  /// Called once an option is tapped.
  final VoidCallback? onChosen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = Theme.of(context).extension<StackColors>()!;
    final chosen = ref.watch(
      prefsChangeNotifierProvider.select((p) => p.decimalSeparator),
    );
    final device = ref.watch(
      localeServiceChangeNotifierProvider.select(
        (l) => l.deviceDecimalSeparator,
      ),
    );
    final style = Util.isDesktop
        ? STextStyles.desktopTextExtraSmall(context)
              .copyWith(color: colors.textDark)
        : STextStyles.titleBold12(context);

    void choose(String? decimalSeparator) =>
        ref.read(prefsChangeNotifierProvider).decimalSeparator =
            decimalSeparator;

    void chooseAndClose(String? decimalSeparator) {
      choose(decimalSeparator);
      onChosen?.call();
    }

    return RadioGroup<String?>(
      groupValue: chosen,
      // The arrow keys move the choice and leave the options open.
      onChanged: choose,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final decimalSeparator in const [null, ".", ","])
            Builder(
              builder: (context) {
                final name = decimalSeparatorName(decimalSeparator, device);
                // One item for a screen reader, read by its name.
                return Semantics(
                  excludeSemantics: true,
                  inMutuallyExclusiveGroup: true,
                  checked: decimalSeparator == chosen,
                  label: name,
                  onTap: () => chooseAndClose(decimalSeparator),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => chooseAndClose(decimalSeparator),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 20,
                            height: 20,
                            // A tap on the radio button is a tap on the row,
                            // also for the option already chosen.
                            child: IgnorePointer(
                              child: Radio<String?>(
                                value: decimalSeparator,
                                activeColor: colors.radioButtonIconEnabled,
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Flexible(child: Text(name, style: style)),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
        ],
      ),
    );
  }
}

/// The decimal separator setting on mobile, as a sheet from the bottom.
class DecimalSeparatorSelectSheet extends StatelessWidget {
  const DecimalSeparatorSelectSheet({super.key});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<StackColors>()!;
    return Container(
      decoration: BoxDecoration(
        color: colors.popupBG,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
      ),
      padding: const EdgeInsets.fromLTRB(24, 10, 24, 24),
      child: SafeArea(
        top: false,
        // Large text can make the options taller than the sheet may be.
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  decoration: BoxDecoration(
                    color: colors.textFieldDefaultBG,
                    borderRadius: BorderRadius.circular(
                      Constants.size.circularBorderRadius,
                    ),
                  ),
                  width: 60,
                  height: 4,
                ),
              ),
              const SizedBox(height: 36),
              Text(
                "Decimal separator",
                style: STextStyles.pageTitleH2(context),
              ),
              const SizedBox(height: 8),
              Text(
                "The character between the whole number and the decimals of "
                "every amount.",
                style: STextStyles.smallMed12(context),
              ),
              const SizedBox(height: 14),
              DecimalSeparatorOptions(
                onChosen: () => Navigator.of(context).pop(),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
