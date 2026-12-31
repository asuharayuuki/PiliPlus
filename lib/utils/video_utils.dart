import 'package:PiliPlus/common/constants.dart';
import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/models/common/video/video_decode_type.dart';
import 'package:PiliPlus/models/video/play/url.dart'
    show AudioItem, VideoItem, FormatItem;
import 'package:PiliPlus/models_new/live/live_room_play_info/codec.dart';
import 'package:PiliPlus/utils/extension/iterable_ext.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:flutter/foundation.dart' show kDebugMode, debugPrint;

(String userAgent, String? referer) playerHeaders(bool grpc) {
  if (grpc) return const (Constants.userAgentApp, null);
  return const (BrowserUa.pc, HttpString.baseUrl);
}

abstract final class VideoUtils {
  static CDNService cdnService = Pref.defaultCDNService;
  static String? liveCdnUrl = Pref.liveCdnUrl;
  static bool disableAudioCDN = Pref.disableAudioCDN;

  static final _mirrorRegex = RegExp(
    r'^https?://(?:upos-\w+-(?!302)\w+|(?:upos|proxy)-tf-[^/]+)\.(?:bilivideo|akamaized)\.(?:com|net)(?::\d{1,5})?/upgcxcode',
  );

  static final _mCdnTfRegex = RegExp(
    r'^https?://(?:(?:(?:\d{1,3}\.){3}\d{1,3}|[^/]+\.mcdn\.bilivideo\.(?:com|cn|net))(?:\:\d{1,5})?/v\d/resource)',
  );

  static String getCdnUrl(
    Iterable<String> urls, {
    CDNService? defaultCDNService,
    bool isAudio = false,
  }) {
    defaultCDNService ??= cdnService;

    if (defaultCDNService == CDNService.baseUrl) {
      return _normalizePort(urls.first);
    }

    if (defaultCDNService == CDNService.akamai &&
        !(isAudio && disableAudioCDN)) {
      // Akamai URLs have their own signature (e.g. hdnts). Replacing another
      // CDN's host preserves the wrong signature and results in HTTP 403.
      // Keep the API-provided URL intact, including its encoded query string.
      return urls.firstWhere(
        (url) => Uri.tryParse(url)?.host == CDNService.akamai.host,
        orElse: () => urls.first,
      );
    }

    String? mcdnTf;
    // 第三方 PCDN（mcdn.bilivideo.cn、edge.mountaintoys.cn 等）或 os=mcdn 的签名绑定原 host，
    // 一旦把 host 替换成 upos-sz-mirrorali 等 UPOS 域名必返回 403（BV1CXSLzdEu5 切低画质失败根因）。
    String? pcdnUrl;

    String last = '';
    for (final url in urls) {
      last = url;
      final parsed = Uri.tryParse(url);
      if (parsed == null || parsed.port > 65535) continue;

      if (_isThirdPartyPcdn(parsed.host)) {
        pcdnUrl ??= url;
        continue;
      }

      if (_mirrorRegex.hasMatch(url)) {
        if (parsed.queryParameters['os'] == 'mcdn') {
          // 真 UPOS 域名且带 os=mcdn：host 签名与域名绑定，同样保留原 host
          pcdnUrl ??= url;
        } else {
          if (defaultCDNService == CDNService.backupUrl ||
              (isAudio && disableAudioCDN)) {
            return _normalizePort(url);
          }
          return parsed
              .replace(host: defaultCDNService.host, port: 443)
              .toString();
        }
      }

      if (_mCdnTfRegex.hasMatch(url)) {
        mcdnTf ??= url;
        continue;
      }

      // 非镜像域名的 /upgcxcode/ 路径（如第三方 CDN 节点）保留原 host，仅规范化 4483
      if (parsed.path.startsWith('/upgcxcode/')) {
        pcdnUrl ??= url;
        continue;
      }

      // may be deprecated
      if (url.contains('szbdyd.com')) {
        final uri = Uri.parse(url);
        final hostname =
            uri.queryParameters['xy_usource'] ?? defaultCDNService.host;
        return _normalizePort(
          uri.replace(scheme: 'https', host: hostname, port: 443).toString(),
        );
      }

      if (kDebugMode) {
        debugPrint('unknown cdn type: $url');
      }
    }

    // 优先返回原样保留 host 的可用候选（第三方 PCDN 或带 os=mcdn 的地址）
    final keepOriginal = pcdnUrl;
    if (keepOriginal != null) return _normalizePort(keepOriginal);

    // 对于 /v1/resource/ 类型的 mcdn 链接，保留原 host:port 直连最稳（签名绑死 host:port）
    if (mcdnTf != null) return _normalizePort(mcdnTf);

    return _normalizePort(last);
  }

  static bool _isThirdPartyPcdn(String host) {
    final h = host.toLowerCase();
    return h.endsWith('.mcdn.bilivideo.cn') ||
        h.endsWith('.mcdn.bilivideo.com') ||
        h.endsWith('.mcdn.bilivideo.net') ||
        h == 'mountaintoys.cn' ||
        h.endsWith('.mountaintoys.cn');
  }

  static final _uposHostRegex = RegExp(
    r'^(?:upos|proxy)-[a-z0-9-]+\.(?:bilivideo|akamaized)\.(?:com|net|cn)$',
  );
  static final _ipv4Regex = RegExp(r'^\d{1,3}(?:\.\d{1,3}){3}$');

  /// 是否为第三方 PCDN 或签名绑定 host:port 的地址（含 os=mcdn、szbdyd、纯 IP、未知域名）。
  /// 这类地址绝不能换 host 或改端口。proxy-tf-* / upos-tf-* 属于 UPOS 体系，不算 PCDN。
  static bool isPcdnUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return true;
    }
    final host = uri.host.toLowerCase();
    if (uri.queryParameters['os'] == 'mcdn' ||
        _isThirdPartyPcdn(host) ||
        host == 'szbdyd.com' ||
        host.endsWith('.szbdyd.com') ||
        host == 'localhost' ||
        _ipv4Regex.hasMatch(host)) {
      return true;
    }
    // 官方 UPOS host（含 upos-* / proxy-tf-*）无论路径如何均不算 PCDN；其余未知非 UPOS 域名不擅自换 host
    return !_uposHostRegex.hasMatch(host);
  }

  /// 仅非 PCDN 的 UPOS 地址允许将 4483 规范化为 https:443。
  static String _normalizePort(String url) {
    final uri = Uri.tryParse(url);
    if (uri != null && uri.port == 4483 && !isPcdnUrl(url)) {
      return uri.replace(scheme: 'https', port: 443).toString();
    }
    return url;
  }

  static String getLiveCdnUrl(CodecItem e, {int index = 0}) {
    final urlInfo = e.urlInfo.getOrFirst(index);
    return (liveCdnUrl ?? urlInfo.host) + e.baseUrl + urlInfo.extra;
  }

  static VideoDecodeFormatType selectCodec(
    Iterable<String> codecs,
    List<VideoDecodeFormatType> preferCodecs,
  ) {
    if (preferCodecs.isNotEmpty) {
      int bestIndex = preferCodecs.length;
      for (final e in codecs) {
        for (int i = 0; i < bestIndex; i++) {
          if (preferCodecs[i].codes.any(e.startsWith)) {
            bestIndex = i;
            if (bestIndex == 0) {
              return preferCodecs[0];
            }
            break;
          }
        }
      }
      if (bestIndex < preferCodecs.length) {
        return preferCodecs[bestIndex];
      }
    }
    return VideoDecodeFormatType.fromString(codecs.first);
  }

  static int _findAvailableVideoQuality(
    List<VideoItem> videoList,
    List<int>? acceptQuality,
    int preferQuality,
  ) {
    final highestVideoQa = videoList.first.id;
    if (preferQuality >= highestVideoQa) {
      return highestVideoQa;
    }

    if (acceptQuality != null && acceptQuality.isNotEmpty) {
      return acceptQuality.findTargetMedia((e) => e, preferQuality);
    }

    return videoList.findTargetMedia((e) => e.id, preferQuality).quality.code;
  }

  static (
    int targetQuality,
    FormatItem targetFormat,
    VideoDecodeFormatType targetDecode,
    VideoItem targetVideo,
  )
  findTargetVideo(
    List<VideoItem> videoList,
    int preferQuality,
    List<int>? acceptQuality,
    List<FormatItem> supportFormats,
    List<VideoDecodeFormatType> preferCodecs,
  ) {
    assert(videoList.isNotEmpty);

    final targetQuality = _findAvailableVideoQuality(
      videoList,
      acceptQuality,
      preferQuality,
    );

    final targetFormat = supportFormats.firstWhere(
      (e) => e.quality == targetQuality,
      orElse: () => supportFormats.first,
    );

    final targetDecode = VideoUtils.selectCodec(
      targetFormat.codecs!,
      preferCodecs,
    );

    final targetQaVideoList = videoList
        .where((e) => e.id == targetQuality)
        .toList();

    final targetVideo = targetQaVideoList.firstWhere(
      (e) => targetDecode.codes.any(e.codecs!.startsWith),
      orElse: () => targetQaVideoList.first,
    );

    return (targetVideo.id, targetFormat, targetDecode, targetVideo);
  }

  static AudioItem findTargetAudio(
    List<AudioItem> audioList,
    int preferQuality,
  ) {
    assert(audioList.isNotEmpty);

    final preferredRank = AudioQuality.fromCode(preferQuality).rank;
    return audioList.findTargetMedia(
      (audio) => AudioQuality.fromCode(audio.id).rank,
      preferredRank,
    );
  }
}
