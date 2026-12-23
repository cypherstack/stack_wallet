import 'package:bs58check/bs58check.dart' as bs58check;
import 'package:convert/convert.dart' show hex;
import 'package:fixnum/fixnum.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

final _viewing = zcash
    .deriveNativeViewingKeys(
      seedHex: zcash
          .nativeMnemonicToSeed(
            'abandon abandon abandon abandon abandon abandon abandon abandon '
            'abandon abandon abandon about',
          )
          .seedHex,
      network: zcash.ZcashNetwork.mainnet,
    )
    .transparent;

/// The transparent address [index] of the test phrase's account on Mainnet:
/// one it gives out, or with [change] one it pays its change to.
String transparentAddress(int index, {bool change = false}) =>
    zcash.deriveNativeTransparentAddressFromViewingKey(
      viewingKeyHex: change ? _viewing.internalIvk! : _viewing.externalIvk!,
      network: zcash.ZcashNetwork.mainnet,
      childIndex: index,
      scope: change
          ? zcash.ZcashTransparentKeyScope.internal
          : zcash.ZcashTransparentKeyScope.external,
    );

var _made = 0;

/// A transaction as a compact block holds it, with an id of its own. It pays
/// [outputs], in which null is the address of someone else, and spends an
/// output of each of [spends], or without any a coin of someone else's.
zcash.CompactTx compactTx(
  List<(String?, int)> outputs, {
  List<(zcash.CompactTx, int)> spends = const [],
}) => zcash.CompactTx(
  txid: hex.decode('${++_made}'.padLeft(64, '0')),
  vin: [
    for (final (transaction, index) in spends)
      zcash.CompactTxIn(prevoutTxid: transaction.txid, prevoutIndex: index),
    if (spends.isEmpty)
      zcash.CompactTxIn(prevoutTxid: List.filled(32, 7), prevoutIndex: _made),
  ],
  vout: [
    for (final (address, value) in outputs)
      zcash.TxOut(value: Int64(value), scriptPubKey: _script(address)),
  ],
);

List<int> _script(String? address) => [
  0x76, 0xa9, 0x14, //
  ...address == null
      ? List.filled(20, 0x78)
      : bs58check.decode(address).sublist(2),
  0x88, 0xac,
];

/// The id of [transaction] as nodes and explorers write it.
String txidOf(zcash.CompactTx transaction) =>
    zcash.reverseTxidByteOrder(hex.encode(transaction.txid));

/// A block with a coinbase of someone else's, or [coinbase], before
/// [transactions]. The hashes are in the byte order of the protocol.
zcash.CompactBlock compactBlock(
  int height,
  String hash, {
  String? previous,
  zcash.CompactTx? coinbase,
  List<zcash.CompactTx> transactions = const [],
}) {
  coinbase = (coinbase ?? compactTx([(null, 1000)])).deepCopy()..vin.clear();
  return zcash.CompactBlock(
    height: Int64(height),
    time: 1700000000 + height,
    hash: hex.decode(hash),
    prevHash: hex.decode(previous ?? '00' * 32),
    vtx: [
      coinbase,
      for (final (i, transaction) in transactions.indexed)
        transaction.deepCopy()..index = Int64(i + 1),
    ],
    chainMetadata: zcash.ChainMetadata(),
  );
}
