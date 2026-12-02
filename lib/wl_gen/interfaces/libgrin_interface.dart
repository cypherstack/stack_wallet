import 'package:grin_native/grin_native.dart';

export '../generated/libgrin_interface_impl.dart';

/// Selects the native Grin backend. The rest of the app uses the API that
/// grin_native re-exports, so every app config depends on grin_native. Only
/// an app configured with GRIN builds its library, and in any other the
/// backend throws instead of calling the missing library.
abstract class LibGrinInterface {
  const LibGrinInterface();

  GrinWalletBackend get backend;
}
