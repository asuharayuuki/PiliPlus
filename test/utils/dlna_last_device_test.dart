import 'package:PiliPlus/utils/dlna_last_device.dart';
import 'package:PiliPlus/utils/dlna_utils.dart';
import 'package:dlna_dart/dlna.dart';
import 'package:dlna_dart/xmlParser.dart';
import 'package:flutter_test/flutter_test.dart';

DLNADevice testDevice() => DLNADevice(
  DeviceInfo(
    'http://192.0.2.1:49152',
    'urn:schemas-upnp-org:device:MediaRenderer:1',
    'Test TV',
    [
      for (final service in ['AVTransport', 'RenderingControl'])
        {
          'serviceType': 'urn:schemas-upnp-org:service:$service:1',
          'serviceId': 'urn:upnp-org:serviceId:$service',
          'controlURL': '_urn:schemas-upnp-org:service:${service}_control',
        },
    ],
  ),
);

void main() {
  test('restored device sends requests to the same control URLs', () {
    final original = testDevice();
    normalizeLegacyDlnaControlUrls(original);

    final restored = DlnaLastDevice.decode(DlnaLastDevice.encode(original))!;

    expect(restored.info.URLBase, original.info.URLBase);
    expect(restored.info.deviceType, original.info.deviceType);
    expect(restored.info.friendlyName, original.info.friendlyName);
    for (final service in ['AVTransport', 'RenderingControl']) {
      expect(restored.controlURL(service), original.controlURL(service));
    }
  });

  test('restored service list can still be normalized in place', () {
    final restored = DlnaLastDevice.decode(
      DlnaLastDevice.encode(testDevice()),
    )!;

    normalizeLegacyDlnaControlUrls(restored);

    // Requests go to the parsed URL, which drops the `./` path segment.
    expect(
      Uri.parse(restored.controlURL('AVTransport')).toString(),
      'http://192.0.2.1:49152/_urn:schemas-upnp-org:service:AVTransport_control',
    );
  });

  test('missing or malformed data is ignored', () {
    for (final raw in [
      null,
      42,
      '',
      'not json',
      '[]',
      '{}',
      '{"URLBase":"","deviceType":"","friendlyName":"","serviceList":[]}',
      '{"URLBase":"http://192.0.2.1","deviceType":"","friendlyName":"",'
          '"serviceList":[1]}',
    ]) {
      expect(DlnaLastDevice.decode(raw), isNull, reason: '$raw');
    }
  });
}
