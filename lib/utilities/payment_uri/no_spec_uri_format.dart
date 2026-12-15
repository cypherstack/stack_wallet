part of 'payment_uri.dart';

/// Coins without a published payment URI.
class NoSpecUriFormat extends GenericUriFormat {
  const NoSpecUriFormat();
}

/// Xelis addresses start with `xel:`, which reads as a scheme.
class _XelisAddressPrefix extends GenericUriFormat {
  const _XelisAddressPrefix();

  @override
  bool isRequest(Uri uri) => false;
}
