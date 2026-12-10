import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../services/zcash_sapling_parameters.dart';
import '../themes/stack_colors.dart';
import '../widgets/loading_indicator.dart';
import '../widgets/desktop/desktop_dialog.dart';
import '../widgets/desktop/primary_button.dart';
import '../widgets/desktop/secondary_button.dart';
import '../widgets/stack_dialog.dart';
import 'text_styles.dart';
import 'util.dart';

/// Makes sure the Sapling parameters are on this device before a Zcash
/// wallet is created or restored, and says whether they are.
///
/// A payment to a Sapling address and a move of Sapling funds are proven with
/// them, so a Zcash wallet is not created, or restored from its phrase, without
/// them: they are downloaded here, and the flow waits for the download. A Stack
/// Backup restore that is told no goes on with the rest of the backup, and the
/// card of its Zcash wallet says why that wallet failed and retries. Opening a
/// wallet does not come here: a send that finds them gone downloads them again
/// (see [ZcashSaplingParameters]). When a setting of the app would not let them
/// be downloaded, the user is asked first, with every such setting named, and
/// they are downloaded only if the user agrees. The settings are left as they
/// are.
///
/// While one flow waits here, another that comes here, as from a second tap,
/// is told no.
Future<bool> ensureZcashSaplingParameters({
  required BuildContext context,
  ZcashSaplingParameters? parameters,
  Future<List<ZcashSaplingDownloadSetting>> Function()? blockingSettings,
}) async {
  final sapling = parameters ?? ZcashSaplingParameters.instance;
  if (!_waiting.add(sapling)) return false;
  try {
    return await _ensure(
      context,
      sapling,
      blockingSettings ?? ZcashSaplingParameters.blockingSettings,
    );
  } finally {
    _waiting.remove(sapling);
  }
}

/// The parameters a flow waits for here.
final _waiting = <ZcashSaplingParameters>{};

Future<bool> _ensure(
  BuildContext context,
  ZcashSaplingParameters sapling,
  Future<List<ZcashSaplingDownloadSetting>> Function() blockingSettings,
) async {
  if (await sapling.isInstalled()) return true;
  final megabytes = (sapling.totalBytes / 1000000).toStringAsFixed(0);
  // The user is asked once for each setting: a download tried again after a
  // failure goes on against the settings they agreed to download against.
  final agreed = <ZcashSaplingDownloadSetting>{};
  while (context.mounted) {
    final settings = await blockingSettings();
    // A download under way, as one the user stopped waiting for, is waited
    // for again. It goes on as it was started, against no setting the user
    // has not agreed to.
    final join = sapling.downloading;
    if (!join && !agreed.containsAll(settings)) {
      if (!context.mounted) return false;
      final why = settings
          .map(
            (setting) => switch (setting) {
              ZcashSaplingDownloadSetting.externalCalls =>
                'External calls are turned off in the privacy settings.',
              ZcashSaplingDownloadSetting.wifiOnly =>
                'This app is set to sync on Wi-Fi only, and this device is '
                    'not on Wi-Fi.',
            },
          )
          .join(' ');
      final stays = settings.length == 1
          ? 'The setting stays as it is.'
          : 'The settings stay as they are.';
      if (!await confirmZcashChoice(
        context,
        title: 'Download the Sapling parameters?',
        message:
            'A Zcash wallet needs the Sapling parameters to spend Sapling '
            'funds or pay a Sapling address. They are a one-time download of '
            '$megabytes\u00a0MB from download.z.cash, shared by all Zcash '
            'wallets on this device.\n\n'
            '$why Download them anyway? $stays',
        confirm: 'Download',
      )) {
        return false;
      }
      agreed.addAll(settings);
    }
    if (!context.mounted) return false;
    final (:installed, :error) = await _download(
      context,
      sapling,
      megabytes: megabytes,
      overrideSettings: !join && settings.isNotEmpty,
    );
    if (installed) return true;
    // Cancelled.
    if (error == null || !context.mounted) return false;
    // Nothing is asked over a page put over the flow meanwhile, as the lock
    // screen of an app that locked while it waited: the flow ends, and the
    // user starts it again.
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    final again = await confirmZcashChoice(
      context,
      title: 'Download failed',
      message:
          'A Zcash wallet needs the Sapling parameters to spend Sapling funds '
          'or pay a Sapling address. '
          '${ZcashSaplingParameters.describe(error)}',
      confirm: 'Try again',
    );
    if (!again) return false;
  }
  return false;
}

/// Shows the download while the flow waits for it, with a button that
/// stops waiting. The download itself goes on, for the next time, unless
/// the settings refuse it: the user agreed to it against them only while
/// waiting for it.
///
/// The screen is taken away by its own route, so that a route pushed over it
/// meanwhile, as the lock screen of an app that locked while it waited, stays.
/// The device's screen stays on while it waits.
Future<({bool installed, Object? error})> _download(
  BuildContext context,
  ZcashSaplingParameters sapling, {
  required String megabytes,
  required bool overrideSettings,
}) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  var installed = false;
  Object? error;
  late final DialogRoute<void> route;
  void close() {
    if (route.isActive) navigator.removeRoute(route);
  }

  route = DialogRoute<void>(
    context: context,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    barrierDismissible: false,
    // The screen covers the whole page, the strips of the system bars too.
    useSafeArea: false,
    builder: (context) => PopScope(
      canPop: false,
      child: _DownloadScreen(
        progress: sapling.progress,
        megabytes: megabytes,
        onCancel: () {
          sapling.withdrawAgreement();
          close();
        },
      ),
    ),
  );
  final keepAwake = !Platform.isLinux && !await WakelockPlus.enabled;
  if (keepAwake) await WakelockPlus.enable();
  try {
    final shown = navigator.push(route);
    unawaited(
      sapling
          .resolve(overrideSettings: overrideSettings)
          .then<void>((_) => installed = true, onError: (Object e) => error = e)
          .whenComplete(close),
    );
    await shown;
  } finally {
    if (keepAwake) await WakelockPlus.disable();
  }
  return (installed: installed, error: error);
}

/// The download, over the whole page: it takes a minute or more, so the page
/// is covered in the colour the app covers it in while a wallet opens.
class _DownloadScreen extends StatelessWidget {
  const _DownloadScreen({
    required this.progress,
    required this.megabytes,
    required this.onCancel,
  });

  final ValueListenable<int?> progress;
  final String megabytes;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final isDesktop = Util.isDesktop;
    final colors = Theme.of(context).extension<StackColors>()!;
    final cancel = SecondaryButton(
      key: const Key('zcash_sapling_download_cancel'),
      label: 'Cancel',
      buttonHeight: isDesktop ? ButtonHeight.l : null,
      onPressed: onCancel,
    );
    final text = colors.loadingOverlayTextColor;
    final screen = Material(
      color: colors.overlay,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      'Downloading the Sapling parameters',
                      textAlign: TextAlign.center,
                      style:
                          (isDesktop
                                  ? STextStyles.desktopH3(context)
                                  : STextStyles.pageTitleH2(context))
                              .copyWith(color: text),
                    ),
                    const SizedBox(height: 8),
                    ValueListenableBuilder<int?>(
                      valueListenable: progress,
                      builder: (context, received, _) => Text(
                        received == null
                            ? 'Connecting'
                            : '${(received / 1000000).toStringAsFixed(0)} '
                                  'of $megabytes\u00a0MB',
                        textAlign: TextAlign.center,
                        style:
                            (isDesktop
                                    ? STextStyles.desktopTextSmall(context)
                                    : STextStyles.itemSubtitle(context))
                                .copyWith(color: text.withValues(alpha: 0.7)),
                      ),
                    ),
                    const SizedBox(height: 40),
                    const LoadingIndicator(width: 100),
                    if (isDesktop) ...[
                      const SizedBox(height: 40),
                      SizedBox(width: 200, child: cancel),
                    ],
                  ],
                ),
              ),
              if (!isDesktop) SizedBox(width: double.infinity, child: cancel),
            ],
          ),
        ),
      ),
    );
    // The screen covers the status bar too: its icons are drawn to show on
    // the screen's colour, as an app bar has them drawn on its own colour.
    final isDark =
        ThemeData.estimateBrightnessForColor(colors.overlay) == Brightness.dark;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle(
        statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
        statusBarBrightness: isDark ? Brightness.dark : Brightness.light,
      ),
      child: screen,
    );
  }
}

/// Asks the user, and says whether they pressed [confirm], the button
/// [confirmKey] finds.
Future<bool> confirmZcashChoice(
  BuildContext context, {
  required String title,
  required String message,
  required String confirm,
  Key confirmKey = const Key('zcash_sapling_confirm'),
}) async {
  final isDesktop = Util.isDesktop;
  final agreed = await showDialog<bool>(
    context: context,
    useSafeArea: true,
    barrierDismissible: true,
    builder: (context) => isDesktop
        ? DesktopDialog(
            maxWidth: 480,
            // Sized to the message, which scrolls in a window too short for it.
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 32),
                  child: Row(
                    children: [
                      const SizedBox(width: 32),
                      Expanded(
                        child: Text(
                          title,
                          style: STextStyles.desktopH3(context),
                        ),
                      ),
                      const SizedBox(width: 32),
                    ],
                  ),
                ),
                Flexible(
                  child: Padding(
                    padding: const EdgeInsets.only(
                      left: 32,
                      right: 32,
                      top: 16,
                      bottom: 32,
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Flexible(
                          child: SingleChildScrollView(
                            child: Text(
                              message,
                              style: STextStyles.desktopTextSmall(context),
                            ),
                          ),
                        ),
                        const SizedBox(height: 32),
                        Row(
                          children: [
                            Expanded(
                              child: SecondaryButton(
                                label: "Cancel",
                                buttonHeight: ButtonHeight.l,
                                onPressed: () => Navigator.of(
                                  context,
                                  rootNavigator: true,
                                ).pop(false),
                              ),
                            ),
                            const SizedBox(width: 16),
                            Expanded(
                              child: PrimaryButton(
                                key: confirmKey,
                                label: confirm,
                                buttonHeight: ButtonHeight.l,
                                onPressed: () => Navigator.of(
                                  context,
                                  rootNavigator: true,
                                ).pop(true),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          )
        : StackDialog(
            title: title,
            message: message,
            leftButton: TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(
                "Cancel",
                style: STextStyles.button(context).copyWith(
                  color: Theme.of(context)
                      .extension<StackColors>()!
                      .accentColorDark,
                ),
              ),
            ),
            rightButton: TextButton(
              key: confirmKey,
              onPressed: () => Navigator.of(context).pop(true),
              style: Theme.of(context)
                  .extension<StackColors>()!
                  .getPrimaryEnabledButtonStyle(context),
              child: Text(confirm, style: STextStyles.button(context)),
            ),
          ),
  );
  return agreed == true;
}
