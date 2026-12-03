import 'package:flutter_test/flutter_test.dart';
import 'package:stackwallet/models/isar/models/contact_entry.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';

void main() {
  test("the addresses of a contact restored from a backup are sorted by "
      "label", () {
    ContactAddressEntry entry(String label) => ContactAddressEntry()
      ..coinName = Bitcoin(CryptoCurrencyNetwork.main).identifier
      ..address = "address $label"
      ..label = label
      ..other = "";
    final contact = ContactEntry(
      name: "Bob",
      addresses: [entry("C"), entry("A"), entry("B")],
      isFavorite: false,
      customId: "id",
    );

    expect(contact.addressesSorted.map((e) => e.label), ["A", "B", "C"]);
  });
}
