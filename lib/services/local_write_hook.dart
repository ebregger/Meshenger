/// Fired after a local CRDT write so the mesh layer can push without waiting
/// for advertisement / scan. Set by [BleNetworkNotifier]; called from chat.
void Function(String messageId)? onLocalCrdtWrite;

/// Zero-query fast-path hook delivering the exact just-written CRDT wire row
/// directly to the v2 persistent-link broadcaster.
void Function(String table, Map<String, dynamic> row)? onLocalCrdtRowWritten;
