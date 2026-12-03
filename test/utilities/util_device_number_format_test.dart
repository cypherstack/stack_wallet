import 'package:decimal/decimal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/utilities/util.dart';

void main() {
  group("Util.deviceNumberFormat", () {
    test("is the locale where intl has the device's separators", () {
      expect(
        Util.deviceNumberFormat(
          locale: "en_US",
          decimalSeparator: ".",
          groupingSeparator: ",",
        ),
        "en_US",
      );
      expect(
        Util.deviceNumberFormat(
          locale: "de_DE",
          decimalSeparator: ",",
          groupingSeparator: ".",
        ),
        "de_DE",
      );
      expect(Util.deviceNumberFormat(locale: "fr_FR"), "fr_FR");
      expect(Util.deviceNumberFormat(), "en_US");
    });

    test("has a key of its own for a region intl doesn't know", () {
      // English with a German region: intl has no en_DE and falls back to en.
      final key = Util.deviceNumberFormat(
        locale: "en_DE",
        decimalSeparator: ",",
        groupingSeparator: ".",
      );

      expect(key, isNot("en_DE"));
      expect(Util.getSymbolsFor(locale: key)?.DECIMAL_SEP, ",");
      expect(Util.getSymbolsFor(locale: key)?.GROUP_SEP, ".");
      expect(Util.getSymbolsFor(locale: "en_DE")?.DECIMAL_SEP, ".");
    });

    test("leaves a locale asked for by name as intl has it", () {
      // Separators customized in the system settings.
      final key = Util.deviceNumberFormat(
        locale: "en_US",
        decimalSeparator: ",",
        groupingSeparator: ".",
      );

      expect(key, isNot("en_US"));
      expect(Util.getSymbolsFor(locale: key)?.DECIMAL_SEP, ",");
      expect(Util.getSymbolsFor(locale: "en_US")?.DECIMAL_SEP, ".");
      expect(Util.getSymbolsFor(locale: "en_US")?.GROUP_SEP, ",");
    });

    test("gives the same key for the same separators", () {
      String key() => Util.deviceNumberFormat(
        locale: "en_NL",
        decimalSeparator: ",",
        groupingSeparator: ".",
      );

      expect(key(), key());
      expect(
        Util.deviceNumberFormat(
          locale: "en_NL",
          decimalSeparator: ",",
          groupingSeparator: " ",
        ),
        isNot(key()),
      );
    });

    test("writes numbers ungrouped where the device does", () {
      final key = Util.deviceNumberFormat(
        locale: "en_US",
        decimalSeparator: ".",
        groupingSeparator: "",
      );

      expect(Util.getSymbolsFor(locale: key)?.GROUP_SEP, "");
    });

    test("doesn't group with the decimal separator", () {
      final key = Util.deviceNumberFormat(
        locale: "en_US",
        decimalSeparator: ",",
        groupingSeparator: ",",
      );

      expect(Util.getSymbolsFor(locale: key)?.DECIMAL_SEP, ",");
      expect(Util.getSymbolsFor(locale: key)?.GROUP_SEP, "");
    });

    test("gives a language intl doesn't know the device's separators", () {
      final key = Util.deviceNumberFormat(
        locale: "yo_NG",
        decimalSeparator: ",",
        groupingSeparator: ".",
      );

      expect(Util.getSymbolsFor(locale: key)?.DECIMAL_SEP, ",");
    });

    test("is what amounts are typed and shown with", () {
      final key = Util.deviceNumberFormat(
        locale: "en_DE",
        decimalSeparator: ",",
        groupingSeparator: ".",
      );

      expect(
        Amount.tryParseEditableAmount("1,5", locale: key, fractionDigits: 8),
        Amount.fromDecimal(Decimal.parse("1.5"), fractionDigits: 8),
      );
      expect(
        Amount.tryParseEditableAmount("1.5", locale: key, fractionDigits: 8),
        isNull,
      );
      expect(
        Amount.formatFixedDecimal(
          Decimal.parse("1.5"),
          fractionDigits: 2,
          locale: key,
        ),
        "1,50",
      );
    });
  });
}
