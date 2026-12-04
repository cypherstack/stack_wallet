import 'package:bs58check/bs58check.dart' as bs58check;
import 'package:convert/convert.dart' show hex;
import 'package:fixnum/fixnum.dart';
import 'package:stackwallet/wallets/wallet/intermediate/zcash_account_session.dart';
import 'package:zcash_flutter/zcash_flutter.dart' as zcash;

const _fixtureMnemonic =
    'abandon abandon abandon abandon abandon abandon '
    'abandon abandon abandon abandon abandon about';
final _transparentIvk = zcash
    .deriveNativeViewingKeys(
      seedHex: zcash.nativeMnemonicToSeed(_fixtureMnemonic).seedHex,
      network: zcash.ZcashNetwork.mainnet,
    )
    .transparent;

String transparentReceiver(
  zcash.ZcashTransparentReceiverScope scope,
  int index,
) {
  final external = scope == zcash.ZcashTransparentReceiverScope.external;
  return zcash.deriveNativeTransparentAddressFromViewingKey(
    viewingKeyHex: external
        ? _transparentIvk.externalIvk!
        : _transparentIvk.internalIvk!,
    network: zcash.ZcashNetwork.mainnet,
    childIndex: index,
    scope: external
        ? zcash.ZcashTransparentKeyScope.external
        : zcash.ZcashTransparentKeyScope.internal,
  );
}

ZcashAuthenticatedTransparentTransaction transparentTransfer(
  Map<String?, int> outputs, {
  String? prevout,
  int tag = 1,
  int height = 2000000,
  String? blockHash,
  zcash.ZcashNetwork network = zcash.ZcashNetwork.mainnet,
}) {
  final branch = switch (network) {
    // NU6.2, which a regtest wallet has from its first block.
    zcash.ZcashNetwork.regtest => 0x5437f330,
    // Mainnet NU5, or NU7 at the fee-reduction fixture's height.
    _ => height == 3589999 ? 0x77190ad9 : 0xc2d6d0b4,
  };
  String le(int n, int len) =>
      hex.encode([for (var i = 0; i < len; i++) (n >> (8 * i)) & 255]);
  final input = prevout == null
      ? le(tag, 1) * 32
      : zcash.reverseTxidByteOrder(prevout);
  final wire = StringBuffer()
    ..write('050000800a27a726')
    ..write(le(branch, 4))
    ..write('00000000')
    ..write(le(height + 40, 4))
    ..write('01${input}0000000000ffffffff')
    ..write(le(outputs.length, 1));
  for (final e in outputs.entries) {
    final hash = e.key == null
        ? '78' * 20
        : hex.encode(bs58check.decode(e.key!).sublist(2));
    wire.write('${le(e.value, 8)}1976a914${hash}88ac');
  }
  wire.write('000000');
  return ZcashAuthenticatedTransparentTransaction(
    summary: zcash.decodeNativeTransaction(
      txHex: wire.toString(),
      network: network,
    ),
    height: height,
    blockHash: blockHash ?? '44' * 32,
    blockTime: 1700000000,
    rawTransactionHex: wire.toString(),
  );
}

List<zcash.ZcashTransparentOutputObservation> transparentOutputs(
  ZcashAuthenticatedTransparentTransaction tx,
) => [
  for (final output in tx.summary.transparent.outputs)
    zcash.ZcashTransparentOutputObservation(
      address: output.address!,
      protocolTxid: zcash.reverseTxidByteOrder(tx.summary.txid),
      outputIndex: output.outputIndex,
      scriptHex: output.scriptHex,
      valueZatoshis: output.valueZatoshis,
      minedHeight: tx.height,
      blockHash: tx.blockHash,
      blockTime: tx.blockTime,
      isCoinbase: false,
    ),
];

zcash.ZcashLightwalletdScanSource transparentBlock(
  int height,
  String hash, {
  String? previous,
}) => zcash.ZcashLightwalletdScanSource([
  zcash.CompactBlock()
    ..height = Int64(height)
    ..time = 1700000000
    ..hash = hex.decode(hash)
    ..prevHash = hex.decode(previous ?? '00' * 32)
    ..ensureChainMetadata(),
]);
