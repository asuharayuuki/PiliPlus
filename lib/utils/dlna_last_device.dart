import 'dart:convert';

import 'package:PiliPlus/utils/storage.dart';
import 'package:dlna_dart/dlna.dart';
import 'package:dlna_dart/xmlParser.dart';

/// Remembers the DLNA renderer the user chose by long-pressing it on the cast
/// page, so the page can offer it right away instead of waiting for SSDP
/// discovery.
///
/// The full [DeviceInfo] is stored, so restoring needs no network request.
/// The entry changes only on the user's request: casting, successful or not,
/// never saves or deletes it. If the renderer's IP or port has changed,
/// casting to it fails and the devices found by the normal search can be
/// used instead.
abstract final class DlnaLastDevice {
  static const _key = 'dlnaLastDevice';

  static DLNADevice? load() => decode(GStorage.localCache.get(_key));

  static Future<void> save(DLNADevice device) =>
      GStorage.localCache.put(_key, encode(device));

  /// Forgets the remembered renderer.
  static Future<void> clear() => GStorage.localCache.delete(_key);

  static String encode(DLNADevice device) {
    final info = device.info;
    return jsonEncode({
      'URLBase': info.URLBase,
      'deviceType': info.deviceType,
      'friendlyName': info.friendlyName,
      'serviceList': info.serviceList,
    });
  }

  static DLNADevice? decode(Object? raw) {
    if (raw is! String) return null;
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final urlBase = map['URLBase'] as String;
      if (urlBase.isEmpty) return null;
      return DLNADevice(
        DeviceInfo(
          urlBase,
          map['deviceType'] as String,
          map['friendlyName'] as String,
          [
            for (final service in map['serviceList'] as List)
              Map<String, String>.from(service as Map),
          ],
        ),
      );
    } catch (_) {
      return null;
    }
  }
}
