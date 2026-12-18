import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mockito/mockito.dart';
import 'package:isar_community/isar.dart';
import 'package:solana/encoder.dart' show SignedTx;
import 'package:solana/solana.dart';
import 'package:stackwallet/db/isar/main_db.dart';
import 'package:stackwallet/models/isar/models/isar_models.dart';
import 'package:stackwallet/models/isar/models/blockchain_data/v2/transaction_v2.dart';
import 'package:stackwallet/utilities/amount/amount.dart';
import 'package:stackwallet/wallets/crypto_currency/crypto_currency.dart';
import 'package:stackwallet/wallets/models/tx_data.dart';
import 'package:stackwallet/wallets/wallet/impl/solana_wallet.dart';
import 'package:stackwallet/wallets/wallet/impl/sub_wallets/solana_token_wallet.dart';

import '../support/isar_test_utils.dart';

class _ParentWallet extends Mock implements SolanaWallet {
  _ParentWallet(this.client, this.keyPair);

  final RpcClient client;
  final Ed25519HDKeyPair keyPair;

  @override
  Solana get cryptoCurrency => Solana(CryptoCurrencyNetwork.main);

  @override
  RpcClient getRpcClient() => client;

  @override
  Future<Ed25519HDKeyPair> getKeyPair() async => keyPair;
}

class _TokenWallet extends SolanaTokenWallet {
  _TokenWallet(super.parentSolanaWallet, super.solContract, MainDB db) {
    mainDB = db;
  }

  @override
  String get walletId => 'token-send-test';
}

void main() {
  setUpAll(initializeTestIsar);

  test('refuses an amount a transfer cannot carry', () async {
    final keyPair = await Ed25519HDKeyPair.random();
    final wallet = _TokenWallet(
      _ParentWallet(RpcClient('http://127.0.0.1:1'), keyPair),
      SolContract(
        address: keyPair.address,
        name: 'Test token',
        symbol: 'TEST',
        decimals: 18,
      ),
      MainDB.instance,
    );

    await expectLater(
      wallet.prepareSend(
        txData: TxData(
          recipients: [
            TxRecipient(
              address: keyPair.address,
              // One more than the greatest signed 64 bit integer.
              amount: Amount(rawValue: BigInt.two.pow(63), fractionDigits: 18),
              isChange: false,
              addressType: AddressType.solana,
            ),
          ],
        ),
      ),
      throwsA(
        isA<ArgumentError>().having(
          (error) => error.message,
          'message',
          contains('too large'),
        ),
      ),
    );
  });

  final scenarios = [
    for (final program in [TokenProgram.programId, Token2022Program.programId])
      for (final recipientExists in [false, true])
        (program: program, recipientExists: recipientExists, failed: false),
    (program: SystemProgram.programId, recipientExists: false, failed: false),
    (program: Token2022Program.programId, recipientExists: false, failed: true),
  ];
  for (final scenario in scenarios) {
    final program = scenario.program;
    test(
      program == SystemProgram.programId
          ? 'rejects unsupported sender token program'
          : scenario.failed
          ? 'on-chain token failure is reported to the confirmation caller'
          : 'checks the destination with $program '
                '(funded recipient wallet: ${scenario.recipientExists})',
      () async {
        final keyPair = await Ed25519HDKeyPair.fromSeedWithHdPath(
          seed: List.filled(32, 1),
          hdPath: "m/44'/501'/0'/0'",
        );
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final http = HttpClient();
        addTearDown(() async {
          http.close(force: true);
          await server.close(force: true);
        });
        final account = {
          'owner': program,
          'lamports': 1,
          'executable': false,
          'rentEpoch': 0,
          'data': ['', 'base64'],
        };
        // A hostile node reports another holder's account for the recipient.
        final decoy = await Ed25519HDKeyPair.fromSeedWithHdPath(
          seed: List.filled(32, 2),
          hdPath: "m/44'/501'/0'/0'",
        );
        final recipient = await Ed25519HDKeyPair.fromSeedWithHdPath(
          seed: List.filled(32, 3),
          hdPath: "m/44'/501'/0'/0'",
        );
        final mint = Ed25519HDPublicKey(List.filled(32, 4));
        final source = Ed25519HDPublicKey(List.filled(32, 5));
        final nonce = await Ed25519HDKeyPair.fromSeedWithHdPath(
          seed: List.filled(32, 6),
          hdPath: "m/44'/501'/0'/0'",
        );
        final expectedAddress = (await Ed25519HDPublicKey.findProgramAddress(
          seeds: [
            recipient.publicKey.bytes,
            Ed25519HDPublicKey.fromBase58(program).bytes,
            mint.bytes,
          ],
          programId: AssociatedTokenAccountProgram.id,
        )).toBase58();
        var mintLookupCount = 0;
        var statusLookupCount = 0;
        late final Isar isar;
        final retryStatusLookup =
            program == TokenProgram.programId && scenario.recipientExists;
        SignedTx? sentTransaction;
        server.listen((request) async {
          final body =
              jsonDecode(await utf8.decoder.bind(request).join()) as Map;
          final params = body['params'] as List;
          final isMintLookup =
              body['method'] == 'getAccountInfo' &&
              params.first == mint.toBase58();
          if (isMintLookup) {
            mintLookupCount++;
          }
          request.response.headers.contentType = ContentType.json;
          if (isMintLookup) {
            request.response.write(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': body['id'],
                'error': {
                  'code': -32000,
                  'message': 'Unexpected mint owner lookup',
                },
              }),
            );
            await request.response.close();
            return;
          }
          if (body['method'] == 'sendTransaction') {
            sentTransaction = SignedTx.decode(params.first as String);
            request.response.write(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': body['id'],
                'result': sentTransaction!.id,
              }),
            );
            await request.response.close();
            return;
          }
          if (body['method'] == 'getSignatureStatuses') {
            statusLookupCount++;
            if (retryStatusLookup && statusLookupCount == 1) {
              expect(
                isar.transactionV2s.countSync(),
                1,
                reason: 'An uncertain RPC result must retain the broadcast transfer',
              );
              request.response.write(
                jsonEncode({
                  'jsonrpc': '2.0',
                  'id': body['id'],
                  'error': {
                    'code': -32000,
                    'message': 'Temporarily unavailable',
                  },
                }),
              );
              await request.response.close();
              return;
            }
          }
          final value = switch (body['method']) {
            'getTokenAccountsByOwner' =>
              params.first == keyPair.address
                  ? <Map<String, Object>>[
                      {'pubkey': source.toBase58(), 'account': account},
                    ]
                  : <Map<String, Object>>[
                      {'pubkey': decoy.address, 'account': account},
                    ],
            'getAccountInfo' when params.first == nonce.address => {
              ...account,
              'owner': SystemProgram.programId,
              'data': [
                base64Encode(
                  List.filled(params[1]['dataSlice']['length'] as int, 0),
                ),
                'base64',
              ],
            },
            'getAccountInfo' when params.first == recipient.address =>
              scenario.recipientExists
                  ? {...account, 'owner': SystemProgram.programId}
                  : null,
            'getAccountInfo' =>
              (params.first == source.toBase58() ||
                      params.first == decoy.address)
                  ? account
                  : null,
            'getLatestBlockhash' => {
              'blockhash': SystemProgram.programId,
              'lastValidBlockHeight': 1,
            },
            'getFeeForMessage' => 5000,
            'getSignatureStatuses' => [
              {
                'slot': 1,
                'confirmations': 1,
                'confirmationStatus': 'confirmed',
                'err': scenario.failed
                    ? {
                        'InstructionError': [0, 'InvalidAccountData'],
                      }
                    : null,
              },
            ],
            _ => throw StateError('Unexpected RPC: ${body['method']}'),
          };
          request.response.write(
            jsonEncode({
              'jsonrpc': '2.0',
              'id': body['id'],
              'result': {
                'context': {'slot': 1},
                'value': value,
              },
            }),
          );
          await request.response.close();
        });
        final client = RpcClient(
          'http://127.0.0.1:${server.port}',
          httpClient: http,
        );
        final directory = await Directory.systemTemp.createTemp(
          'sol-token-confirmation-',
        );
        isar = await Isar.open(
          [TransactionV2Schema],
          directory: directory.path,
          name: 'sol-token-confirmation',
          inspector: false,
        );
        addTearDown(() async {
          await isar.close();
          await directory.delete(recursive: true);
        });
        final db = MainDB.instance;
        await db.initMainDB(mock: isar);
        final wallet = _TokenWallet(
          _ParentWallet(client, keyPair),
          SolContract(
            address: mint.toBase58(),
            name: 'Test token',
            symbol: 'TEST',
            decimals: 6,
          ),
          db,
        );
        final amount = Amount(rawValue: BigInt.one, fractionDigits: 6);
        Future<TxData> prepare(String address) => wallet.prepareSend(
          txData: TxData(
            recipients: [
              TxRecipient(
                address: address,
                amount: amount,
                isChange: false,
                addressType: AddressType.solana,
              ),
            ],
            memo: 'token memo',
          ),
        );
        if (program != SystemProgram.programId &&
            !scenario.recipientExists &&
            !scenario.failed) {
          // A token account can have an on-curve address. An ATA is off-curve.
          await expectLater(prepare(decoy.address), throwsArgumentError);
          await expectLater(prepare(expectedAddress), throwsArgumentError);
          await expectLater(prepare(nonce.address), throwsArgumentError);
          expect(sentTransaction, isNull);
        }
        final prepared = prepare(recipient.address);
        if (program == SystemProgram.programId) {
          await expectLater(
            prepared,
            throwsA(
              isA<Exception>().having(
                (error) => error.toString(),
                'message',
                contains('Unsupported token program'),
              ),
            ),
          );
          expect(mintLookupCount, 0);
          return;
        }
        final result = await prepared;
        expect(mintLookupCount, 0);
        expect(result.solInstructions!.last.programId.toBase58(), program);
        // The destination is the recipient's derived ATA whatever token
        // account the node claims the recipient holds.
        expect(
          result.solInstructions!.last.accounts[2].pubKey.toBase58(),
          expectedAddress,
          reason: 'A node-reported account must never choose the destination',
        );
        final creation = result.solInstructions!.first;
        expect(creation.programId, AssociatedTokenAccountProgram.id);
        expect(creation.data.toList(), [1], reason: 'CreateIdempotent');
        expect(creation.accounts[0].pubKey, keyPair.publicKey);
        expect(creation.accounts[1].pubKey.toBase58(), expectedAddress);
        expect(creation.accounts[2].pubKey, recipient.publicKey);
        expect(creation.accounts[3].pubKey, mint);
        expect(creation.accounts[4].pubKey.toBase58(), SystemProgram.programId);
        expect(creation.accounts[5].pubKey.toBase58(), program);
        // A trailing instruction must not change which program the pending
        // record derives the recipient account from.
        final sending = scenario.recipientExists
            ? [
                ...result.solInstructions!,
                MemoInstruction(signers: const [], memo: 'trailing'),
              ]
            : result.solInstructions!;
        final confirmation = wallet.confirmSend(
          txData: result.copyWith(solInstructions: sending),
        );
        if (scenario.failed) {
          await expectLater(
            confirmation,
            throwsA(
              isA<Exception>().having(
                (error) => error.toString(),
                'message',
                contains('Transaction failed'),
              ),
            ),
          );
          expect(
            isar.transactionV2s.countSync(),
            0,
            reason: 'A definitive on-chain failure must not leave a pending transfer',
          );
        } else {
          final confirmed = await confirmation;
          expect(confirmed.txids, [sentTransaction!.id]);
        }
        expect(mintLookupCount, 0);
        expect(statusLookupCount, retryStatusLookup ? 2 : 1);
        expect(sentTransaction!.signatures, hasLength(1));
        final signedInstructions = sentTransaction!
            .decompileMessage()
            .instructions;
        expect(signedInstructions[1].programId, MemoProgram.id);
        expect(utf8.decode(signedInstructions[1].data.toList()), 'token memo');
        expect(signedInstructions[2].programId.toBase58(), program);
        expect(signedInstructions, hasLength(sending.length));
        for (var i = 0; i < sending.length; i++) {
          final expected = sending[i];
          final actual = signedInstructions[i];
          expect(actual.programId, expected.programId);
          expect(actual.data.toList(), expected.data.toList());
          expect(
            actual.accounts.map((e) => e.pubKey),
            expected.accounts.map((e) => e.pubKey),
          );
        }
        if (!scenario.failed) {
          expect(
            isar.transactionV2s
                .where()
                .findAllSync()
                .single
                .outputs
                .single
                .addresses,
            [
              signedInstructions[result.solInstructions!.length - 1]
                  .accounts[2]
                  .pubKey
                  .toBase58(),
            ],
          );
        }
      },
    );
  }
}
