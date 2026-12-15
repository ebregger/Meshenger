import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers/chat_provider.dart';
import '../providers/database_provider.dart';
import '../providers/identity_provider.dart';
import '../providers/ble_network_provider.dart';
import '../services/local_write_hook.dart';
import '../services/ui_debug_snapshot.dart';

class ApiService {
  static HttpServer? _server;

  // Network simulation variables
  static double dropRate = 0.0;
  static String? ignoreMac;

  static Future<void> start(ProviderContainer container) async {
    if (_server != null) return;

    try {
      _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 8080);
      debugPrint('Stress Test API running on port 8080');

      _server!.listen((HttpRequest request) async {
        final path = request.uri.path;

        try {
          if (path == '/info' && request.method == 'GET') {
            final identityService = container.read(identityServiceProvider);
            final nodeId = await identityService.getOrCreateMyNodeId();
            _respond(request, 200, {'nodeId': nodeId, 'status': 'ok'});
          } else if (path == '/messages' && request.method == 'GET') {
            final db = await container.read(databaseProvider.future);
            final msgs = await db.fetchTextMessages();
            // Return only fields needed for propagation checking to minimize payload size
            final jsonList = msgs
                .map((m) => {'msgId': m.msgId, 'textContent': m.textContent})
                .toList();
            _respond(request, 200, {'messages': jsonList});
          } else if (path == '/has_message' && request.method == 'GET') {
            final needle = request.uri.queryParameters['text'] ?? '';
            final db = await container.read(databaseProvider.future);
            final msgs = await db.fetchTextMessages();
            final found =
                needle.isNotEmpty &&
                msgs.any((m) => m.textContent.contains(needle));
            _respond(request, 200, {'found': found, 'text': needle});
          } else if (path == '/ui' && request.method == 'GET') {
            // What the chat list has painted — revision bumps only when UI content changes.
            _respond(request, 200, UiDebugSnapshot.toJson());
          } else if (path == '/peers' && request.method == 'GET') {
            final peers =
                container.read(activePeersProvider).asData?.value ?? const [];
            _respond(request, 200, {
              'peers': [
                for (final p in peers)
                  {
                    'id': p.id,
                    'name': p.name,
                    'status': p.status.name,
                    'macAddress': p.macAddress,
                    'routeViaId': p.routeViaId,
                    'routeViaName': p.routeViaName,
                    'lastSeenMs': p.lastSeen.millisecondsSinceEpoch,
                    'rssiDbm': p.rssiDbm,
                    'rssiSeenMs': p.rssiSeenAt?.millisecondsSinceEpoch,
                  },
              ],
            });
          } else if (path == '/send' && request.method == 'POST') {
            final bodyStr = await utf8.decoder.bind(request).join();
            var body = <String, dynamic>{};
            if (bodyStr.isNotEmpty) {
              try {
                body = jsonDecode(bodyStr);
              } catch (_) {}
            }
            final text =
                body['text']?.toString() ?? 'Stress Test Message Ping!';

            final chatActions = container.read(chatActionsProvider.notifier);
            final hasChatSyncHook =
                onLocalCrdtRowWritten != null || onLocalCrdtWrite != null;
            final messageId = await chatActions.sendMessage(
              text,
              conversationId: body['conversationId']?.toString() ?? '',
            );
            // ChatActions invokes this hook after storing; the API fallback
            // covers sends made before the mesh provider installs the hook.
            if (!hasChatSyncHook && messageId != null) {
              container
                  .read(bleNetworkProvider.notifier)
                  .onLocalDatabaseWrite(
                    messageId: messageId,
                    source: 'api_fallback',
                  );
            }

            _respond(request, 200, {
              'status': 'sent',
              'text': text,
              'msgId': messageId,
            });
          } else if (path == '/config' && request.method == 'POST') {
            final bodyStr = await utf8.decoder.bind(request).join();
            var body = <String, dynamic>{};
            if (bodyStr.isNotEmpty) {
              try {
                body = jsonDecode(bodyStr);
              } catch (_) {}
            }

            if (body.containsKey('dropRate')) {
              dropRate = (body['dropRate'] as num).toDouble();
            }
            if (body.containsKey('ignoreMac')) {
              ignoreMac = body['ignoreMac']?.toString();
            }
            if (body.containsKey('reset') && body['reset'] == true) {
              dropRate = 0.0;
              ignoreMac = null;
            }
            if (body.containsKey('unboundedChat')) {
              ChatPaging.showEverything = body['unboundedChat'] == true;
              container
                  .read(chatLimitProvider.notifier)
                  .state = ChatPaging.showEverything
                  ? ChatPaging.unbounded
                  : ChatPaging.initialLimit;
            }

            _respond(request, 200, {
              'status': 'configured',
              'dropRate': dropRate,
              'ignoreMac': ignoreMac,
              'unboundedChat': ChatPaging.showEverything,
            });
          } else if (path == '/clear_messages' && request.method == 'POST') {
            // Stress reset: wipe chat only — keep display names in `users`.
            final db = await container.read(databaseProvider.future);
            final cleared = await db.clearTextMessages();
            container.read(bleNetworkProvider.notifier).onLocalDatabaseWrite();
            _respond(request, 200, {
              'status': 'cleared',
              'messagesRemoved': cleared,
            });
          } else if (path == '/pause_scan' && request.method == 'POST') {
            await container.read(bleNetworkProvider.notifier).stopScanning();
            _respond(request, 200, {'status': 'scan_paused'});
          } else if (path == '/resume_scan' && request.method == 'POST') {
            await container.read(bleNetworkProvider.notifier).startScanning();
            _respond(request, 200, {'status': 'scan_resumed'});
          } else if (path == '/reset_ble' && request.method == 'POST') {
            await container
                .read(bleNetworkProvider.notifier)
                .resetTransportAndAdvertise();
            _respond(request, 200, {'status': 'ble_reset'});
          } else if (path == '/transport_stats' && request.method == 'GET') {
            final stats = await container
                .read(bleNetworkProvider.notifier)
                .getTransportStats();
            _respond(request, 200, stats);
          } else if (path == '/topology' && request.method == 'GET') {
            final topo = container
                .read(bleNetworkProvider.notifier)
                .getTopologySnapshot();
            _respond(request, 200, topo);
          } else if (path == '/bench_link' && request.method == 'POST') {
            final bodyStr = await utf8.decoder.bind(request).join();
            var body = <String, dynamic>{};
            if (bodyStr.isNotEmpty) {
              try {
                body = jsonDecode(bodyStr);
              } catch (_) {}
            }
            final peerNodeId = body['peerNodeId']?.toString() ?? '';
            final pingCount = (body['pingCount'] as num?)?.toInt() ?? 20;
            final bulkBytes = (body['bulkBytes'] as num?)?.toInt() ?? 131072;
            final report = await container
                .read(bleNetworkProvider.notifier)
                .runLinkBenchmark(
                  peerNodeId: peerNodeId,
                  pingCount: pingCount,
                  bulkBytes: bulkBytes,
                );
            _respond(request, 200, report);
          } else {
            _respond(request, 404, {'error': 'Not found: $path'});
          }
        } catch (e, st) {
          debugPrint('API Error: $e\\n$st');
          _respond(request, 500, {'error': e.toString()});
        }
      });
    } catch (e) {
      debugPrint('Failed to start API Server: $e');
    }
  }

  static void _respond(
    HttpRequest request,
    int statusCode,
    Map<String, dynamic> data,
  ) {
    request.response
      ..statusCode = statusCode
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(data))
      ..close();
  }
}
