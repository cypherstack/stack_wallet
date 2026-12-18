part of 'payment_uri.dart';

/// Coins without a published payment URI.
class NoSpecUriFormat extends GenericUriFormat {
  const NoSpecUriFormat();
}

/// Schemes that start an address or a link, not a payment request: Xelis
/// addresses start with `xel:`, and Epic Cash and MimbleWimbleCoin addresses
/// may be written as an `http(s)://` or `mailto:` link.
class _NotARequest extends GenericUriFormat {
  const _NotARequest();

  @override
  bool isRequest(Uri uri) => false;
}
