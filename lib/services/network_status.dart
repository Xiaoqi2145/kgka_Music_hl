import 'dart:io';

import 'package:flutter/services.dart';

enum NetworkStatus { online, unverified, offline }

/// Local OS state only. Never wait for a remote reachability probe.
Future<NetworkStatus> readNetworkStatus() async {
  try {
    if (Platform.isAndroid) {
      final status = await const MethodChannel('kgka_music_hl/network')
          .invokeMethod<String>('status')
          .timeout(const Duration(milliseconds: 100));
      if (status != null) return NetworkStatus.values.byName(status);
    }
  } catch (_) {
    // A background engine may have no activity channel.
  }
  try {
    return (await NetworkInterface.list(
          includeLinkLocal: false,
        ).timeout(const Duration(milliseconds: 100))).isEmpty
        ? NetworkStatus.offline
        : NetworkStatus.online;
  } catch (_) {
    return NetworkStatus.online;
  }
}
