import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  await testMain();
  // testWidgets initializes the test binding when it is declared. Only those
  // files load the fonts, so that a file without widget tests keeps real HTTP.
  if (BindingBase.debugBindingType() != null) {
    setUpAll(() async {
      for (final weight in FontWeight.values) {
        GoogleFonts.inter(fontWeight: weight);
        GoogleFonts.roboto(fontWeight: weight);
        GoogleFonts.roboto(fontWeight: weight, fontStyle: FontStyle.italic);
      }
      await GoogleFonts.pendingFonts().catchError((_) => <void>[]);
    });
  }
}
