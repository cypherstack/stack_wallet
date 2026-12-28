import 'package:flutter/material.dart';

import '../../themes/stack_colors.dart';
import '../../utilities/route_presentation.dart';
import '../../utilities/text_styles.dart';
import '../../utilities/util.dart';
import '../../widgets/custom_loading_overlay.dart';
import '../../widgets/desktop/desktop_dialog.dart';
import '../../widgets/desktop/desktop_dialog_close_button.dart';
import '../../widgets/stack_dialog.dart';

/// Pushes a current-aware loading overlay using the shared Slatepack scrim
/// and [CustomLoadingOverlay].
Future<
  ({
    T? value,
    Object? error,
    StackTrace? stackTrace,
    bool canPresentResult,
    bool aborted,
  })
>
runWithSlatepackLoadingOverlay<T>({
  required BuildContext context,
  required String message,
  required Future<T> Function() action,
}) {
  return runWithCurrentAwareOverlay<T>(
    context: context,
    useSafeArea: false,
    builder: (overlayContext) {
      final overlayColor = Theme.of(overlayContext)
          .extension<StackColors>()!
          .overlay
          .withValues(alpha: 0.6);
      return PopScope(
        canPop: false,
        child: Container(
          color: overlayColor,
          child: CustomLoadingOverlay(message: message, eventBus: null),
        ),
      );
    },
    action: action,
  );
}

/// Shows an informational dialog on mobile and desktop without popping
/// [DesktopHomeView] off the root navigator.
Future<void> showSlatepackOkDialog({
  required BuildContext context,
  required String title,
  required String message,
  bool waitForDismissalAnimation = false,
}) async {
  Widget buildDialog(BuildContext _) => StackOkDialog(
    title: title,
    message: message,
    desktopPopRootNavigator: Util.isDesktop,
    maxWidth: Util.isDesktop ? 400 : null,
  );

  if (!waitForDismissalAnimation) {
    return showDialog<void>(context: context, builder: buildDialog);
  }

  final navigator = Navigator.of(context, rootNavigator: true);
  final route = DialogRoute<void>(
    context: context,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    builder: buildDialog,
  );
  await navigator.push(route);
  await route.completed;
  if (navigator.mounted) {
    await WidgetsBinding.instance.endOfFrame;
  }
}

/// Asks whether to go ahead, on mobile and desktop, without popping
/// [DesktopHomeView] off the root navigator. True only for [confirmLabel].
Future<bool> showSlatepackConfirmDialog({
  required BuildContext context,
  required String title,
  required String message,
  String confirmLabel = "Continue",
}) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  final route = DialogRoute<bool>(
    context: context,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    builder: (dialogContext) {
      final colors = Theme.of(dialogContext).extension<StackColors>()!;
      return StackDialog(
        title: title,
        message: message,
        width: Util.isDesktop ? 400 : null,
        leftButton: TextButton(
          style: colors.getSecondaryEnabledButtonStyle(dialogContext),
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: Text(
            "Cancel",
            style: STextStyles.button(dialogContext)
                .copyWith(color: colors.accentColorDark),
          ),
        ),
        rightButton: TextButton(
          style: colors.getPrimaryEnabledButtonStyle(dialogContext),
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: Text(confirmLabel, style: STextStyles.button(dialogContext)),
        ),
      );
    },
  );
  final result = await navigator.push(route);
  await route.completed;
  if (navigator.mounted) {
    await WidgetsBinding.instance.endOfFrame;
  }
  return result ?? false;
}

/// Shows a slatepack screen as a dialog: a [DesktopDialog] on desktop, a
/// bottom sheet style [StackDialogBase] on mobile.
Future<T?> showSlatepackPopup<T>({
  required BuildContext context,
  required Widget child,
  bool barrierDismissible = true,
  bool waitForDismissalAnimation = false,
}) async {
  final isDesktop = Util.isDesktop;

  Widget buildPopup(BuildContext dialogContext) {
    final Widget popup;
    if (isDesktop) {
      popup = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: DesktopDialog(maxWidth: 700, maxHeight: null, child: child),
      );
    } else {
      final mediaInset = MediaQuery.viewInsetsOf(dialogContext).bottom;
      // Dialog routes can expose a MediaQuery with consumed insets. Read the
      // owning view as well so the mobile popup still follows the IME.
      final viewInset = MediaQueryData.fromView(View.of(dialogContext))
          .viewInsets
          .bottom;
      final keyboardInset = mediaInset > viewInset ? mediaInset : viewInset;
      popup = StackDialogBase(
        keyboardPaddingAmount: keyboardInset,
        child: child,
      );
    }
    return barrierDismissible ? popup : PopScope(canPop: false, child: popup);
  }

  if (!waitForDismissalAnimation) {
    return showDialog<T>(
      context: context,
      barrierDismissible: barrierDismissible,
      // Mobile StackDialogBase applies its own safe-area sheet layout.
      useSafeArea: isDesktop,
      builder: buildPopup,
    );
  }

  final navigator = Navigator.of(context, rootNavigator: true);
  final route = DialogRoute<T>(
    context: context,
    barrierDismissible: barrierDismissible,
    useSafeArea: isDesktop,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    builder: buildPopup,
  );
  final result = await navigator.push(route);
  await route.completed;
  if (navigator.mounted) {
    await WidgetsBinding.instance.endOfFrame;
  }
  return result;
}

/// Title and body for a slatepack popup. On desktop the title row carries a
/// close button and the body scrolls.
class SlatepackPopupLayout extends StatelessWidget {
  const SlatepackPopupLayout({
    super.key,
    required this.title,
    required this.child,
  });

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (Util.isDesktop) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                child: Padding(
                  padding: const EdgeInsets.only(left: 32),
                  child: Text(title, style: STextStyles.desktopH3(context)),
                ),
              ),
              const DesktopDialogCloseButton(),
            ],
          ),
          Flexible(
            child: SingleChildScrollView(
              child: Padding(
                padding: const EdgeInsets.only(left: 32, right: 32, bottom: 32),
                child: child,
              ),
            ),
          ),
        ],
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(title, style: STextStyles.pageTitleH2(context)),
        const SizedBox(height: 16),
        child,
      ],
    );
  }
}
