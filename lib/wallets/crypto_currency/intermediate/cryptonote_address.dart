import 'package:blockchain_utils/base58/base58_xmr.dart';

/// wallet2 checks the network, checksum and format. An all-zero public key
/// can still pass its point check. Wownero and Salvium have multi-byte network
/// prefixes, so skip the varint before checking each key separately.
bool hasNonzeroAddressKeys(String address) {
  if (address.contains('\x00')) return false;

  // A zero key always contains full zero Base58 blocks. Valid payment IDs and
  // keys can contain "111" too, so only inspect those candidates.
  if (!address.contains('111')) return true;
  if (address.length > 128) return false;
  try {
    final bytes = Base58XmrDecoder.decode(address);
    final offset = bytes.indexWhere((byte) => byte < 0x80) + 1;
    if (offset == 0) return false;
    // Two 32-byte keys, an optional 8-byte payment ID and a 4-byte checksum.
    final size = bytes.length - offset;
    if (size != 68 && size != 76) return false;
    return bytes.skip(offset).take(32).any((byte) => byte != 0) &&
        bytes.skip(offset + 32).take(32).any((byte) => byte != 0);
  } on Exception {
    return false;
  } on RangeError {
    return false;
  }
}
