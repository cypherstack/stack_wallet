import 'package:flutter/material.dart';

import '../themes/stack_colors.dart';
import '../utilities/text_styles.dart';
import '../utilities/util.dart';
import '../wallets/isar/models/wallet_info.dart';
import 'rounded_white_container.dart';
import 'wallet_info_row/sub_widgets/wallet_info_row_coin_icon.dart';

class FailedWalletCard extends StatelessWidget {
  const FailedWalletCard({super.key, required this.info});

  final WalletInfo info;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<StackColors>()!;
    return RoundedWhiteContainer(
      padding: Util.isDesktop
          ? const EdgeInsets.symmetric(vertical: 14, horizontal: 20)
          : const EdgeInsets.all(10),
      borderColor: Util.isDesktop ? colors.backgroundAppBar : null,
      child: Row(
        children: [
          WalletInfoCoinIcon(coin: info.coin),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              info.name,
              overflow: TextOverflow.ellipsis,
              style: Util.isDesktop
                  ? STextStyles.desktopTextExtraSmall(context)
                        .copyWith(color: colors.textDark)
                  : STextStyles.titleBold12(context),
            ),
          ),
          const SizedBox(width: 12),
          Text(
            "Failed to load",
            style:
                (Util.isDesktop
                        ? STextStyles.desktopTextExtraSmall(context)
                        : STextStyles.itemSubtitle12(context))
                    .copyWith(color: colors.textError),
          ),
        ],
      ),
    );
  }
}
