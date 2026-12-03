import 'dart:async';

import 'package:cs_locale/cs_locale.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/services/locale_service.dart';
import 'package:stackwallet/utilities/util.dart';

const _american = LocaleSettings(
  locale: Locale("en", "US"),
  decimalSeparator: ".",
  groupingSeparator: ",",
);

/// A device whose settings the test sets and announces.
class _Device extends CsLocale {
  LocaleSettings now = _american;
  Object? failure;
  final _changes = StreamController<LocaleSettings>.broadcast();

  void change(LocaleSettings settings) {
    now = settings;
    _changes.add(settings);
  }

  @override
  Future<LocaleSettings> current() async {
    if (failure != null) {
      throw failure!;
    }
    return now;
  }

  @override
  Stream<LocaleSettings> get settings => Stream.multi((listener) {
    listener.add(now);
    final subscription = _changes.stream.listen(listener.add);
    listener.onCancel = subscription.cancel;
  });
}

void main() {
  late _Device device;
  late LocaleService service;
  late int notified;

  setUp(() {
    device = _Device();
    service = LocaleService(csLocale: device);
    notified = 0;
    service.addListener(() => notified++);
  });

  tearDown(() => service.dispose());

  test("reads the device's number format", () async {
    device.now = const LocaleSettings(
      locale: Locale("en", "DE"),
      decimalSeparator: ",",
      groupingSeparator: ".",
    );

    await service.loadLocale();

    expect(Util.getSymbolsFor(locale: service.locale)?.DECIMAL_SEP, ",");
    expect(notified, 1);
  });

  test("keeps intl's name where it has the device's separators", () async {
    device.now = const LocaleSettings(
      locale: Locale("de", "DE"),
      decimalSeparator: ",",
      groupingSeparator: ".",
    );

    await service.loadLocale(notify: false);

    expect(service.locale, "de_DE");
    expect(notified, 0);
  });

  test("keeps its locale where the device can't be read", () async {
    device.failure = Exception("no native side");

    await service.loadLocale();

    expect(service.locale, "en_US");
    expect(notified, 0);
  });

  test("follows separators changed apart from the language", () async {
    service.follow();
    await pumpEventQueue();
    expect(service.locale, "en_US");
    expect(notified, 0);

    device.change(
      const LocaleSettings(
        locale: Locale("en", "US"),
        decimalSeparator: ",",
        groupingSeparator: ".",
      ),
    );
    await pumpEventQueue();

    expect(Util.getSymbolsFor(locale: service.locale)?.DECIMAL_SEP, ",");
    expect(notified, 1);

    // The same format again changes nothing.
    device.change(
      const LocaleSettings(
        locale: Locale("en", "US"),
        decimalSeparator: ",",
        groupingSeparator: ".",
      ),
    );
    await pumpEventQueue();

    expect(notified, 1);
  });
}
