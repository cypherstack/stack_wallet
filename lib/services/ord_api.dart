import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../app_config.dart';
import '../networking/http.dart';
import '../utilities/prefs.dart';
import 'tor_service.dart';

class OrdAPI {
  final String baseUrl;
  final HTTP _client = const HTTP();

  OrdAPI({required this.baseUrl});

  static const _jsonHeaders = {'Accept': 'application/json'};

  ({InternetAddress host, int port})? get _proxyInfo =>
      !AppConfig.hasFeature(AppFeature.tor)
      ? null
      : Prefs.instance.useTor
      ? TorService.sharedInstance.getProxyInfo()
      : null;

  static const _timeout = Duration(seconds: 10);
  DateTime? _retryAfter;

  Future<Response> _request(String path) async {
    try {
      return await _client
          .get(
            url: Uri.parse('$baseUrl/$path'),
            headers: _jsonHeaders,
            proxyInfo: _proxyInfo,
            connectionTimeout: _timeout,
          )
          .timeout(_timeout);
    } on TimeoutException {
      _retryAfter = DateTime.now().add(_timeout);
      rethrow;
    } on IOException {
      _retryAfter = DateTime.now().add(_timeout);
      rethrow;
    }
  }

  Future<String> _get(String path) async {
    final retryAfter = _retryAfter;
    if (retryAfter != null && DateTime.now().isBefore(retryAfter)) {
      throw const HttpException('Ord is temporarily unavailable');
    }
    final response = await _request(path);
    if (response.code == HttpStatus.ok) return response.body;

    // A single output can fail on a working server. Check status before
    // treating a server error on that output as an outage.
    var code = response.code;
    if (code >= 500 && path != 'status') code = (await _request('status')).code;
    if (code >= 500 || code == HttpStatus.tooManyRequests) {
      _retryAfter = DateTime.now().add(_timeout);
    }
    throw HttpException(
      'Ord returned HTTP ${response.code}',
      uri: Uri.parse('$baseUrl/$path'),
    );
  }

  /// An empty result can be saved for this outpoint and confirming block.
  Future<List<String>> getInscriptionIdsForOutput(
    String txid,
    int vout,
    int? blockHeight,
    String? blockHash,
  ) async {
    final outpoint = '$txid:$vout';
    Future<Map<String, dynamic>> readOutput() async {
      final output =
          jsonDecode(await _get('output/$outpoint')) as Map<String, dynamic>;
      if (output['inscriptions'] is! List ||
          (output['outpoint'] == null && output['transaction'] == null) ||
          (output['outpoint'] != null && output['outpoint'] != outpoint) ||
          (output['transaction'] != null && output['transaction'] != txid)) {
        throw const FormatException('Invalid ord output response');
      }
      return output;
    }

    var output = await readOutput();
    if ((output['inscriptions'] as List).isEmpty) {
      // Compare the confirming block before caching a result for this chain.
      if (blockHeight == null ||
          blockHeight <= 0 ||
          blockHash == null ||
          blockHash.isEmpty ||
          (await _get('blockhash/$blockHeight')).trim() != blockHash) {
        throw const FormatException('Ord has not indexed the confirming block');
      }
      // Older servers can fetch an output from their node before indexing it.
      if (!output.containsKey('indexed')) output = await readOutput();
    }
    final ids = List<String>.from(output['inscriptions'] as List);
    if (ids.isNotEmpty) return ids;

    final confirmations = output['confirmations'];
    if ((output.containsKey('confirmations') &&
            (confirmations is! int || confirmations <= 0)) ||
        (output.containsKey('indexed') && output['indexed'] != true) ||
        (output.containsKey('spent') && output['spent'] != false)) {
      throw const FormatException('Ord could not verify this unspent output');
    }

    // Some ord releases index UTXOs even with inscription indexing disabled.
    final status = jsonDecode(await _get('status'));
    if (status is! Map<String, dynamic> ||
        status['inscription_index'] != true ||
        status['unrecoverably_reorged'] != false) {
      throw const FormatException('Ord could not verify its inscription index');
    }
    return const <String>[];
  }

  Future<Map<String, dynamic>> getInscriptionData(String inscriptionId) async =>
      jsonDecode(await _get('inscription/$inscriptionId'))
          as Map<String, dynamic>;

  /// Build the content URL for an inscription.
  String contentUrl(String inscriptionId) => '$baseUrl/content/$inscriptionId';
}
