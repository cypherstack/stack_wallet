import 'package:flutter_test/flutter_test.dart';
import 'package:solana/encoder.dart' show AccountMeta;
import 'package:solana/solana.dart';
import 'package:stackwallet/wallets/wallet/impl/solana_wallet.dart';

void main() {
  final transfer = SystemInstruction.transfer(
    fundingAccount: Ed25519HDPublicKey.fromBase58(
      "9WzDXwBbmkg8ZTbNMqUxvQRAyrZzDsGYdLVL9zYtAWWM",
    ),
    recipientAccount: Ed25519HDPublicKey.fromBase58(
      "mvines9iiHiQTysrwkJjGf2gb9Ex9jXJX8ns3qwf2kN",
    ),
    lamports: 1,
  );

  test("a transfer holds the references of a request after its accounts", () {
    const references = [
      "82ZJ7nbGpixjeDCmEhUcmwXYfvurzAgGdtSMuHnUgyny",
      "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v",
    ];
    final withReferences = withSolanaPayReferences(transfer, references);

    expect(withReferences.programId, transfer.programId);
    expect(withReferences.data, transfer.data);
    expect(
      withReferences.accounts.take(transfer.accounts.length),
      transfer.accounts,
    );
    expect(withReferences.accounts.skip(transfer.accounts.length), [
      for (final reference in references)
        AccountMeta.readonly(
          pubKey: Ed25519HDPublicKey.fromBase58(reference),
          isSigner: false,
        ),
    ]);
  });

  test("a transfer without references is left as it is", () {
    expect(withSolanaPayReferences(transfer, const []), same(transfer));
    expect(withSolanaPayReferences(transfer, null), same(transfer));
  });
}
