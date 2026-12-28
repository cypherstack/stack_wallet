import 'dart:async';

import 'package:cs_locale/cs_locale.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/number_symbols.dart';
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
  Completer<LocaleSettings>? pending;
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
    return pending?.future ?? Future.value(now);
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

  test("an older direct read cannot overwrite the device stream", () async {
    device.pending = Completer<LocaleSettings>();
    final read = service.loadLocale();
    service.follow();
    device.change(const LocaleSettings(decimalSeparator: ","));
    await pumpEventQueue();
    device.pending!.complete(_american);
    await read;
    expect(service.deviceDecimalSeparator, ",");
  });

  test("a pending direct read can finish after disposal", () async {
    final temporaryService = LocaleService(csLocale: device);
    device.pending = Completer<LocaleSettings>();
    final read = temporaryService.loadLocale();
    temporaryService.dispose();
    device.pending!.complete(const LocaleSettings(decimalSeparator: ","));
    await read;
    expect(temporaryService.deviceDecimalSeparator, ".");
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

  group("a decimal separator chosen in the settings", () {
    NumberSymbols symbols() => Util.getSymbolsFor(locale: service.locale)!;

    test("replaces the device's, ungrouped where it is the device's grouping "
        "separator", () async {
      await service.loadLocale();
      notified = 0;

      service.useDecimalSeparator(",");

      expect(symbols().DECIMAL_SEP, ",");
      expect(symbols().GROUP_SEP, "");
      expect(service.deviceDecimalSeparator, ".");
      expect(notified, 1);

      service.useDecimalSeparator(null);

      expect(service.locale, "en_US");
      expect(notified, 2);
    });

    test("keeps the device's grouping where they differ", () async {
      // Grouped with spaces in the system settings, where intl's en_US has
      // ",".
      device.now = const LocaleSettings(
        locale: Locale("en", "US"),
        decimalSeparator: ".",
        groupingSeparator: " ",
      );
      await service.loadLocale();

      service.useDecimalSeparator(",");

      expect(symbols().DECIMAL_SEP, ",");
      expect(symbols().GROUP_SEP, " ");
      expect(service.deviceDecimalSeparator, ".");
    });

    test("that is the device's own changes nothing", () async {
      await service.loadLocale();
      notified = 0;

      service.useDecimalSeparator(".");

      expect(service.locale, "en_US");
      expect(notified, 0);
    });

    test(
      "applies before the device is read and as the device changes",
      () async {
        service.useDecimalSeparator(",", notify: false);
        expect(symbols().DECIMAL_SEP, ",");
        expect(notified, 0);

        service.follow();
        await pumpEventQueue();
        expect(symbols().DECIMAL_SEP, ",");
        expect(service.deviceDecimalSeparator, ".");

        device.change(
          const LocaleSettings(
            locale: Locale("de", "DE"),
            decimalSeparator: ",",
            groupingSeparator: ".",
          ),
        );
        await pumpEventQueue();

        // The device now writes "1.234,5" itself.
        expect(service.locale, "de_DE");
        expect(service.deviceDecimalSeparator, ",");
      },
    );

    test("tells its listeners when only the device's own changes", () async {
      device.now = const LocaleSettings(
        locale: Locale("fr", "FR"),
        decimalSeparator: ",",
        groupingSeparator: "\u202f",
      );
      service.useDecimalSeparator(".", notify: false);
      service.follow();
      await pumpEventQueue();
      final locale = service.locale;
      notified = 0;

      device.change(
        const LocaleSettings(
          locale: Locale("fr", "FR"),
          decimalSeparator: ".",
          groupingSeparator: "\u202f",
        ),
      );
      await pumpEventQueue();

      // Numbers are written as before, but the settings name the device's
      // separator.
      expect(service.locale, locale);
      expect(service.deviceDecimalSeparator, ".");
      expect(notified, 1);
    });
  });
}
