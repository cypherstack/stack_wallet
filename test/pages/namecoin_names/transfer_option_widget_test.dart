import 'package:flutter_test/flutter_test.dart';

import '../send_view/support/send_view_cases.dart';

void main() {
  final view = [nameTransfer];

  view.test("a scanned payment request fills the address", (f) async {
    await f.scan(f.request);
    expect(f.address, f.view.address);
  });

  view.test("a pasted address loses the space and the lines after "
      "it", (f) async {
    await f.paste("${f.view.address} \nnote");
    expect(f.address, f.view.address);
  });

  view.test("an address pasted from the keyboard over two lines is "
      "joined", (f) async {
    await f.type("N1add\nress");
    expect(f.address, "N1address");
  });
}
