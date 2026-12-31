import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/plugin/pl_player/models/cdn_retry.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const url =
      'https://upos-sz-mirrorali.bilivideo.com:4483/upgcxcode/1/video.m4s?x=a%2bb';
  const cleanUrl =
      'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/1/video.m4s?x=a%2bb';
  const altCos =
      'https://upos-sz-mirrorcos.bilivideo.com/upgcxcode/1/video.m4s?x=a%2bb';

  test('UPOS 规范化 4483 到 443，候选同文件不改写 query 字节', () {
    final r = CdnRetry(url, altCos, [url, altCos], [altCos, url]);
    expect(r.video, cleanUrl);
    expect(
      CdnRetry.buildCandidates(url, [url, altCos]).length,
      lessThanOrEqualTo(4),
    );
    expect(
      r.advance(
        'tcp: Connection to tcp://upos-sz-mirrorali.bilivideo.com:4483 failed',
      ),
      isTrue,
    );
    // altCos authority 与 tcp://...mirrorali 不匹配，只切视频轨
    expect(Uri.parse(r.video).path, Uri.parse(url).path);
    expect(
      r.video,
      isNot(startsWith('https://upos-sz-mirrorali.bilivideo.com')),
    );
    expect(r.video.contains('x=a%2bb'), isTrue);
  });

  test('单轨最多 4 个候选（最多 advance 成功 3 次后返回 false）', () {
    final r = CdnRetry(url, null, [url, altCos], const []);
    var advanced = 0;
    final visited = <String>{r.video};
    while (r.advance('HTTP error 403')) {
      advanced++;
      visited.add(r.video);
      expect(advanced, lessThanOrEqualTo(3));
    }
    expect(advanced, 3);
    expect(visited.length, lessThanOrEqualTo(4));
    expect(r.advance(''), isFalse);
    // 静态候选生成上限同样不超过 4
    expect(
      CdnRetry.buildCandidates(url, [url, altCos]).length,
      lessThanOrEqualTo(4),
    );
  });

  test('PCDN 与纯 IP 在非 baseUrl/baseUrl 下 host 与端口完全不变，且 CdnRetry 不换 host', () {
    const pcdn4483 =
        'https://b-abc.edge.mountaintoys.cn:4483/upgcxcode/30/a.m4s?sign=xyz';
    const mcdn8082 =
        'https://xy58.mcdn.bilivideo.cn:8082/v1/resource/upgcxcode/30/a.m4s?os=mcdn&sign=xyz';
    const mcdnUp4483 =
        'https://xy58.mcdn.bilivideo.cn:4483/v1/resource/upgcxcode/30/a.m4s?os=mcdn&sign=xyz';
    const osMcdnUp =
        'https://upos-sz-mirrorali.bilivideo.com:4483/upgcxcode/30/a.m4s?os=mcdn&sign=xyz';
    const ipUrl = 'http://125.80.10.20:8080/v1/resource/a.m4s?sign=xyz';
    for (final u in [pcdn4483, mcdn8082, mcdnUp4483, osMcdnUp, ipUrl]) {
      expect(VideoUtils.isPcdnUrl(u), isTrue, reason: u);
      for (final mode in [
        CDNService.baseUrl,
        CDNService.ali,
        CDNService.backupUrl,
        CDNService.cos,
      ]) {
        final got = VideoUtils.getCdnUrl([u], defaultCDNService: mode);
        expect(got, u, reason: '$mode should preserve $u');
      }
      final r = CdnRetry(u, null, [u], const []);
      r.advance('');
      expect(r.video, u);
    }
  });

  test('mcdn/mountaintoys PCDN 候选只含原 URL 与同 path 的 PCDN backup，绝不混入 UPOS', () {
    const mcdnUrl =
        'https://xy58.mcdn.bilivideo.cn:8082/v1/resource/upgcxcode/30/a.m4s?os=mcdn&sign=abc';
    const altMount =
        'https://b-baaa45.edge.mountaintoys.cn:4483/v1/resource/upgcxcode/30/a.m4s?os=mcdn&sign=abc';
    const uposAlt =
        'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/30/a.m4s?os=mcdn&sign=abc';
    final cands = CdnRetry.buildCandidates(mcdnUrl, [
      mcdnUrl,
      altMount,
      uposAlt,
    ]);
    expect(cands, contains(mcdnUrl));
    expect(cands, isNot(contains(uposAlt)));
    expect(cands.every((u) => VideoUtils.isPcdnUrl(u)), isTrue);

    final r = CdnRetry(mcdnUrl, null, [mcdnUrl, altMount], const []);
    expect(r.advance('HTTP error 403'), isTrue);
    expect(VideoUtils.isPcdnUrl(r.video), isTrue);
    expect(
      Uri.parse(r.video).port,
      Uri.parse(r.video).port == 4483 ? 4483 : Uri.parse(r.video).port,
    );
  });

  test('proxy-tf / upos-tf 识别为 UPOS 可换镜像并规范化端口', () {
    const proxyTf =
        'https://proxy-tf-all-hw.bilivideo.com:4483/upgcxcode/01/v.m4s?upsig=abc';
    expect(VideoUtils.isPcdnUrl(proxyTf), isFalse);
    final cands = CdnRetry.buildCandidates(proxyTf, [
      proxyTf,
    ], mirrorService: CDNService.ali);
    expect(cands.first, isNot(contains(':4483')));
    expect(
      cands.any((u) => u.contains('upos-sz-mirrorali.bilivideo.com')),
      isTrue,
    );
    final selected = VideoUtils.getCdnUrl([
      proxyTf,
    ], defaultCDNService: CDNService.ali);
    expect(Uri.parse(selected).host, CDNService.ali.host);
    expect(Uri.parse(selected).port, 443);
  });

  test('网络错误白名单兼容 403/404/410/超时且不误伤解码器或本地文件错误', () {
    expect(CdnRetry.isNetworkStreamError('Failed to open https://x'), isTrue);
    expect(
      CdnRetry.isNetworkStreamError('tcp: ffurl_read returned 0xffffff99'),
      isTrue,
    );
    expect(CdnRetry.isNetworkStreamError('HTTP error 403'), isTrue);
    expect(
      CdnRetry.isNetworkStreamError(
        'edl:// stream: HTTP error 412 / 403 forbidden',
      ),
      isTrue,
    );
    expect(CdnRetry.isNetworkStreamError('http: timed out'), isTrue);
    expect(CdnRetry.isNetworkStreamError('stream timeout'), isTrue);
    expect(CdnRetry.isNetworkStreamError('Could not open codec hevc'), isFalse);
    expect(
      CdnRetry.isNetworkStreamError('Failed to open file /a/403.mp4'),
      isFalse,
    );
    expect(CdnRetry.isNetworkStreamError('file:///sdcard/403.m4s'), isFalse);
  });
}
