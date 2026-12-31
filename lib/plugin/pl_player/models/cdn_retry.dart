import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/utils/video_utils.dart';

/// Keep the original query bytes and only use mirrors supplied for this track.
class CdnRetry {
  /// 单轨最多候选数（初始 URL + 最多 3 次切换，总计最多打开 4 次）。
  static const int maxCandidates = 4;

  static final _mirror = RegExp(
    r'^https?://(?:upos|proxy)-[a-z0-9-]+\.(?:bilivideo|akamaized)\.(?:com|net)(?::4483)?/upgcxcode/',
  );

  /// 只对非 PCDN 的 UPOS 地址把 :4483 规范化为默认 443（其余原样返回）。
  static String standardPort(String url) =>
      _mirror.hasMatch(url) && url.contains(':4483/upgcxcode/')
      ? url.replaceFirst(':4483/upgcxcode/', '/upgcxcode/')
      : url;

  static bool _isHttp(String url) {
    final uri = Uri.tryParse(url);
    return uri != null && (uri.scheme == 'http' || uri.scheme == 'https');
  }

  static String? _authority(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return null;
    return '${uri.host}:${uri.port}';
  }

  static String _canonAuthority(String a) => a.endsWith(':4483')
      ? a.replaceFirst(RegExp(r':4483$'), ':443')
      : (a.contains(':') ? a : '$a:443');

  static bool _sameTrackFile(Uri current, String candidate) {
    final cu = Uri.tryParse(candidate);
    if (cu == null) return false;
    if (cu.path == current.path) return true;
    // mcdn 的 /v1/resource/upgcxcode/... 与 upos 的 /upgcxcode/... 前缀不同但文件名一致
    return current.pathSegments.isNotEmpty &&
        cu.pathSegments.isNotEmpty &&
        current.pathSegments.last == cu.pathSegments.last &&
        current.pathSegments.last.contains('.');
  }

  /// 生成单轨候选列表（最多 [maxCandidates] 个，去重、保序）：
  /// - PCDN（mcdn / mountaintoys / os=mcdn / 纯 IP 等）：绝不改 host 或端口，只取原 URL 与同文件名的原样 backupUrl；
  /// - UPOS（含 proxy-tf / upos-tf）：先保留规范化端口后的当前 URL，再接同文件 UPOS 备份与配置 CDN/ali/cos 镜像 host。
  static List<String> buildCandidates(
    String current,
    Iterable<String> mirrors, {
    CDNService? mirrorService,
  }) {
    if (current.isEmpty) return const [];
    final parsedCurrent = _isHttp(current) ? Uri.tryParse(current) : null;
    final nonSwappable =
        !_isHttp(current) ||
        VideoUtils.isPcdnUrl(current) ||
        parsedCurrent?.queryParameters['os'] == 'akam' ||
        current.contains('hdnts=');
    if (nonSwappable) {
      final seen = <String>{current};
      final result = <String>[current];
      for (final m in mirrors) {
        if (result.length >= maxCandidates) break;
        if (!_isHttp(m)) {
          continue;
        }
        final cu = Uri.parse(current);
        final mu = Uri.parse(m);
        // PCDN 严格同 path 才复用原始 backupUrl，避免 /v1/resource 与 /upgcxcode 跨前缀混用
        if (mu.path != cu.path) {
          continue;
        }
        if (seen.add(m)) {
          result.add(m);
        }
      }
      return result;
    }

    final base = standardPort(current);
    final baseUri = Uri.parse(base);
    final seen = <String>{base};
    final result = <String>[base];
    for (final m in mirrors) {
      if (result.length >= maxCandidates) break;
      if (!_isHttp(m) || VideoUtils.isPcdnUrl(m)) {
        continue;
      }
      if (!_sameTrackFile(baseUri, m)) {
        continue;
      }
      final norm = standardPort(m);
      if (seen.add(norm)) {
        result.add(norm);
      }
    }
    // 不在此处隐式读取 VideoUtils.cdnService（其静态默认值依赖 Hive Pref，单测未初始化时会抛异常）
    final service = mirrorService ?? CDNService.ali;
    final mirrorHosts = <String?>[
      service.host,
      CDNService.ali.host,
      CDNService.cos.host,
      CDNService.hw.host,
    ];
    for (final host in mirrorHosts) {
      if (result.length >= maxCandidates) break;
      if (host == null || host.isEmpty || host == baseUri.host) continue;
      final swapped = baseUri
          .replace(host: host, port: 443, scheme: 'https')
          .toString();
      if (seen.add(swapped)) result.add(swapped);
    }
    return result;
  }

  /// 判断 mpv 的 stream.error 文本是否为可重试的网络流错误（排除解码器/本地文件错误）。
  static bool isNetworkStreamError(String event) {
    if (event.startsWith('tcp: Connection to tcp://') ||
        event.startsWith('Failed to open https://') ||
        event.startsWith('Failed to open http://') ||
        event.startsWith('Can not open external file https://') ||
        event.startsWith('Can not open external file http://') ||
        event.startsWith('tcp: ffurl_read returned ')) {
      return true;
    }
    if (event.startsWith('file://') ||
        event.startsWith('Failed to open file')) {
      return false;
    }
    final lower = event.toLowerCase();
    final networkish =
        lower.contains('http') ||
        lower.contains('tcp') ||
        lower.contains('ffurl') ||
        lower.contains('network') ||
        lower.contains('socket') ||
        lower.contains('stream');
    if (!networkish) return false;
    return event.contains('403') ||
        event.contains('404') ||
        event.contains('410') ||
        lower.contains('timed out') ||
        lower.contains('timeout') ||
        lower.contains('etimedout');
  }

  CdnRetry(
    String video,
    String? audio,
    Iterable<String> videos,
    Iterable<String> audios,
  ) : video = VideoUtils.isPcdnUrl(video) ? video : standardPort(video),
      audio = audio == null
          ? null
          : (VideoUtils.isPcdnUrl(audio) ? audio : standardPort(audio)),
      _videos = buildCandidates(video, videos),
      _audios = audio == null
          ? const <String>[]
          : buildCandidates(audio, audios),
      _videoIndex = 0,
      _audioIndex = 0;

  String video;
  String? audio;
  final List<String> _videos, _audios;
  int _videoIndex, _audioIndex;
  int _attempts = 0;

  bool advance(String error) {
    // 最多 3 次推进 = 初始 1 次 + 重试 3 次，共最多 4 次打开/候选。
    if (_attempts >= maxCandidates - 1) return false;
    final target = RegExp(r'tcp://([^/ ]+)').firstMatch(error)?.group(1);
    bool matches(String? url) =>
        target == null ||
        (url != null &&
            _authority(url) != null &&
            _canonAuthority(_authority(url)!) == _canonAuthority(target));

    final changeVideo = matches(video) && _videoIndex + 1 < _videos.length;
    final changeAudio = matches(audio) && _audioIndex + 1 < _audios.length;
    if (!changeVideo && !changeAudio) {
      // 没有任何其他候选时，仅保留第一次失败的原地重连一次。
      if (_attempts == 0) {
        _attempts++;
        return true;
      }
      return false;
    }
    if (changeVideo) video = _videos[++_videoIndex];
    if (changeAudio) audio = _audios[++_audioIndex];
    _attempts++;
    return true;
  }
}
