import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const cosov =
      'https://upos-sz-mirrorcosov.bilivideo.com/upgcxcode/01/video.m4s'
      '?os=cosovbv&upsig=cosov-signature';
  const akamai =
      'https://upos-hz-mirrorakam.akamaized.net/upgcxcode/01/video.m4s'
      '?os=akam&upsig=akamai-signature&hdnts=exp%3D123~hmac%3Dabc&x=one%2btwo';
  const mcdn = 'https://example.mcdn.bilivideo.cn:4483/v1/resource/video.m4s';

  setUp(() {
    VideoUtils.cdnService = CDNService.akamai;
    VideoUtils.disableAudioCDN = false;
  });

  test('Akamai selects its signed backup without changing any bytes', () {
    expect(VideoUtils.getCdnUrl([cosov, akamai]), akamai);
  });

  test('Akamai keeps a signed primary URL', () {
    expect(VideoUtils.getCdnUrl([akamai, cosov]), akamai);
  });

  test('Akamai finds its backup after a relay URL', () {
    expect(VideoUtils.getCdnUrl([mcdn, cosov, akamai]), akamai);
  });

  test('missing Akamai backup preserves the original primary URL', () {
    expect(VideoUtils.getCdnUrl([cosov]), cosov);
    expect(VideoUtils.getCdnUrl([mcdn, cosov]), mcdn);
  });

  test('Akamai selects the signed audio backup too', () {
    expect(VideoUtils.getCdnUrl([cosov, akamai], isAudio: true), akamai);
  });

  test('disabled audio CDN still keeps the original audio mirror', () {
    VideoUtils.disableAudioCDN = true;
    expect(VideoUtils.getCdnUrl([cosov, akamai], isAudio: true), cosov);
    expect(VideoUtils.getCdnUrl([cosov, akamai]), akamai);
  });

  test('base and backup selection retain their existing behavior', () {
    expect(
      VideoUtils.getCdnUrl([
        mcdn,
        cosov,
        akamai,
      ], defaultCDNService: CDNService.baseUrl),
      mcdn,
    );
    expect(
      VideoUtils.getCdnUrl([
        mcdn,
        cosov,
        akamai,
      ], defaultCDNService: CDNService.backupUrl),
      cosov,
    );
  });

  test('other configured mirrors retain their existing behavior', () {
    expect(
      VideoUtils.getCdnUrl([cosov, akamai], defaultCDNService: CDNService.ali),
      Uri.parse(cosov).replace(host: CDNService.ali.host).toString(),
    );
  });

  test('replacing a PCDN host also drops its custom port', () {
    const path = '/upgcxcode/01/audio.m4s?os=mcdn&upsig=signature';
    const expected = 'https://upos-sz-mirroralib.bilivideo.com$path';
    for (final url in [
      'https://abc.edge.mountaintoys.cn:4483$path',
      'https://upos-sz-mirrorcoso1.bilivideo.com:4483$path',
      'http://abc.edge.mountaintoys.cn:4483$path',
    ]) {
      expect(
        VideoUtils.getCdnUrl([url], defaultCDNService: CDNService.alib),
        expected,
      );
    }
    expect(
      VideoUtils.getCdnUrl([
        'https://abc.edge.mountaintoys.cn:4483$path',
      ], defaultCDNService: CDNService.backupUrl),
      'https://${CDNService.ali.host}$path',
    );
  });

  test('replacing a mirror host always uses https on the default port', () {
    const path = '/upgcxcode/01/video.m4s?os=cosbv&upsig=signature';
    for (final origin in [
      'http://upos-sz-mirrorcos.bilivideo.com',
      'https://upos-sz-mirrorcos.bilivideo.com',
    ]) {
      expect(
        VideoUtils.getCdnUrl([
          '$origin$path',
        ], defaultCDNService: CDNService.alib),
        'https://upos-sz-mirroralib.bilivideo.com$path',
      );
    }
  });

  test('Akamai hostname must match exactly', () {
    const lookalike =
        'https://upos-hz-mirrorakam.akamaized.net.example.com/video.m4s';
    expect(VideoUtils.getCdnUrl([cosov, lookalike, akamai]), akamai);
    expect(VideoUtils.getCdnUrl([cosov, lookalike]), cosov);
  });
}
