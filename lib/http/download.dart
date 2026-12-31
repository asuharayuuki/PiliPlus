import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/account_type.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/video_decode_type.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/models_new/download/bili_download_entry_info.dart';
import 'package:PiliPlus/models_new/download/bili_download_media_file_info.dart';
import 'package:PiliPlus/services/quality_unlock_service.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/quality_unlock_proto.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:collection/collection.dart';

/// 解锁可获取的会员高画质档位；指定单档 qn 时走单次 gRPC（8s 超时）
const Set<int> _unlockQnSet = {112, 116, 120, 125, 126, 127, 129};

abstract final class DownloadHttp {
  static const String referer = "https://www.bilibili.com/";
  static const String userAgent = "Bilibili Freedoooooom/MarkII";

  static const String unlockUserAgent = PlayViewUniteCodec.pinkUa;

  /// 按流来源给出下载请求头：
  /// - 解锁流（PlayViewUnite）：必须粉版 UA 且不带 Referer（空/省略 Referer 均 206，带 B 站 Referer 会 403）；
  /// - 普通 HTTP 流：浏览器 PC UA + B 站 Referer（实测 upos / mcdn / mountaintoys 均 206）。
  /// 会员高画质档（112/116/120/125/126/127/129）返回单档 qn 精准拉取（仅 1 次 gRPC，超时 8s）；
  /// 普通画质返回 null，维持默认 125+116 合并行为。
  static int? unlockSingleQn(int preferedQuality) =>
      _unlockQnSet.contains(preferedQuality) ? preferedQuality : null;

  static Map<String, String> headersForStream(bool isUnlockStream) =>
      isUnlockStream
      ? const {'user-agent': unlockUserAgent}
      : const {'user-agent': BrowserUa.pc, 'referer': referer};

  /// 根据视频轨是否来自解锁接口挑选同源音轨候选列表。
  /// 返回候选列表与音轨来源（最终请求头仍按实际选中的 [AudioItem.isUnlockStream] 生成）。
  static ({List<AudioItem> candidates, bool isUnlockAudio}) audioCandidatesFor(
    PlayUrlModel response, {
    required bool isUnlockVideo,
  }) {
    final dashAudio = response.dash?.audio ?? const <AudioItem>[];
    final backups = response.httpAudioBackups;
    final httpAudios = backups != null
        ? <AudioItem>[for (final list in backups.values) ...list]
        : dashAudio.where((a) => !a.isUnlockStream).toList();

    if (isUnlockVideo) {
      final unlockAudios = dashAudio.where((a) => a.isUnlockStream).toList();
      if (unlockAudios.isNotEmpty) {
        return (candidates: unlockAudios, isUnlockAudio: true);
      }
      if (httpAudios.isNotEmpty) {
        return (candidates: httpAudios, isUnlockAudio: false);
      }
      return (candidates: dashAudio, isUnlockAudio: false);
    }

    if (httpAudios.isNotEmpty) {
      return (candidates: httpAudios, isUnlockAudio: false);
    }
    return (candidates: dashAudio, isUnlockAudio: false);
  }

  static Future<BiliDownloadMediaInfo> getVideoUrl({
    required BiliDownloadEntryInfo entry,
    SourceInfo? source,
    PageInfo? pageData,
    EpInfo? ep,
  }) async {
    final isLogin = Accounts.get(AccountType.video).isLogin;
    final res = await VideoHttp.videoUrl(
      avid: entry.avid,
      bvid: entry.bvid,
      cid: entry.cid,
      seasonId: entry.seasonId,
      epid: ep?.episodeId,
      qn: entry.preferedVideoQuality,
      tryLook: !isLogin && Pref.p1080,
      videoType: switch (ep?.from) {
        'pugv' => VideoType.pugv,
        != null when isLogin => VideoType.pgc,
        _ => VideoType.ugc,
      },
      voiceBalance: true,
    );
    if (res case Success(:final response)) {
      final dash = response.dash;

      // segments
      if (ep != null) entry.segments = response.clipInfoList;
      // volume
      entry.volume = response.volume;

      if (dash != null) {
        // 尝试合并官方试看接口的完整高画质流（失败静默回退原 HTTP 流）
        if (Pref.enableUnlockQuality &&
            QualityUnlockService.canTryUnlock &&
            entry.avid > 0 &&
            entry.bvid.isNotEmpty) {
          try {
            await QualityUnlockService.mergeUnlockedStreams(
              response,
              aid: entry.avid,
              bvid: entry.bvid,
              cid: entry.cid,
              // 会员高画质档走单 qn 精准拉取（1 次 gRPC，超时 8s），避免多档串行超时
              qn: DownloadHttp.unlockSingleQn(entry.preferedVideoQuality),
            );
          } catch (_) {}
        }

        final (
          int targetQuality,
          FormatItem targetFormat,
          VideoDecodeFormatType targetDecode,
          VideoItem videoDash,
        ) = VideoUtils.findTargetVideo(
          dash.video!,
          entry.preferedVideoQuality,
          response.acceptQuality,
          response.supportFormats!,
          Pref.preferCodecs,
        );
        final videoUrl = VideoUtils.getCdnUrl(videoDash.playUrls);

        // 实际选中的画质只写入 typeTag / videoQuality（及清晰度描述），不改写
        // preferedVideoQuality：它必须保留用户最初请求的画质，否则解锁流首次合并
        // 失败回退到低画质后，重试会一直按低画质去合并/选轨。
        applySelectedVideoQuality(
          entry,
          targetQuality: targetQuality,
          description:
              targetFormat.displayDesc ??
              VideoQuality.fromCode(targetQuality).shortDesc,
        );

        Type2File? audioFile;
        final preferAudioQa = entry.preferedAudioQuality ?? Pref.defaultAudioQa;
        final audioCandidates = audioCandidatesFor(
          response,
          isUnlockVideo: videoDash.isUnlockStream,
        ).candidates;
        AudioItem? audioDash;
        if (audioCandidates.isNotEmpty) {
          audioDash = VideoUtils.findTargetAudio(
            audioCandidates,
            preferAudioQa,
          );

          // 同视频：preferedAudioQuality 保留用户偏好，audioQuality 记录本次实际音轨。
          entry
            ..audioQuality = audioDash.id
            ..audioQualityPithyDescription = audioDash.quality;

          final audioUrl = VideoUtils.getCdnUrl(
            audioDash.playUrls,
            isAudio: true,
          );
          audioFile = Type2File(
            id: audioDash.id,
            baseUrl: audioUrl,
            bandwidth: audioDash.bandWidth ?? 0,
            codecid: audioDash.codecid ?? 0,
            size: 0,
            md5: '',
            noRexcode: false,
            frameRate: audioDash.frameRate ?? '',
            width: audioDash.width ?? 1,
            height: audioDash.height ?? 1,
            dashDrmType: 0,
          );
          entry.hasDashAudio = true;
        }

        final Type2File videoFile;
        if (entry.audioOnly) {
          if (audioFile != null) {
            videoFile = audioFile;
            audioFile = null;
          } else {
            throw DownloadStatus.noAudioFile;
          }
        } else {
          videoFile = Type2File(
            id: videoDash.id,
            baseUrl: videoUrl,
            bandwidth: videoDash.bandWidth ?? 0,
            codecid: videoDash.codecid ?? 0,
            size: 0,
            md5: '',
            noRexcode: false,
            frameRate: videoDash.frameRate ?? '',
            width: videoDash.width ?? 1,
            height: videoDash.height ?? 1,
            dashDrmType: 0,
          );
        }

        // 以最终放入 video[] / audio[] 的具体流为准生成各自 headers（音画严格同源）
        final videoTrackIsUnlock = entry.audioOnly
            ? (audioDash?.isUnlockStream ?? false)
            : videoDash.isUnlockStream;
        final videoHeaders = headersForStream(videoTrackIsUnlock);
        final audioHeaders = audioDash == null
            ? null
            : headersForStream(audioDash.isUnlockStream);

        return Type2(
          duration: dash.duration!,
          video: [videoFile],
          audio: audioFile != null ? [audioFile] : null,
          referer: videoHeaders['referer'] ?? '',
          userAgent: videoHeaders['user-agent'],
          videoHeaders: videoHeaders,
          audioHeaders: audioHeaders,
        );
      } else {
        if (entry.audioOnly) {
          throw DownloadStatus.noAudioFile;
        }
        final first = response.durl!.first;
        final List<Type1Segment> segmentList = [
          Type1Segment(
            backupUrls: [],
            bytes: first.size ?? 0,
            duration: first.length ?? 0,
            md5: '',
            metaUrl: '',
            order: first.order ?? 0,
            url: VideoUtils.getCdnUrl(first.playUrls),
          ),
        ];
        final FormatItem? formatItem = response.supportFormats
            ?.firstWhereOrNull((e) => e.quality == response.quality);
        final String description =
            formatItem?.displayDesc ?? VideoQuality.clear480.shortDesc;
        final int targetVideoQa =
            formatItem?.quality ?? VideoQuality.clear480.code;

        entry.mediaType = 1;
        applySelectedVideoQuality(
          entry,
          targetQuality: targetVideoQa,
          description: description,
        );

        final List<Type1PlayerCodecConfig> playerCodecConfigList = [
          Type1PlayerCodecConfig(player: "IJK_PLAYER", useIjkMediaCodec: false),
          Type1PlayerCodecConfig(
            player: "ANDROID_PLAYER",
            useIjkMediaCodec: false,
          ),
        ];

        return Type1(
          from: pageData?.from ?? ep?.from,
          quality: targetVideoQa,
          typeTag: entry.typeTag,
          description: description,
          playerCodecConfigList: playerCodecConfigList,
          segmentList: segmentList,
          parseTimestampMilli: 0,
          availablePeriodMilli: 0,
          isDownloaded: false,
          isResolved: true,
          timeLength: 0,
          marlinToken: '',
          videoCodecId: 0,
          videoProject: true,
          format: response.format!,
          playerError: 0,
          needVip: false,
          needLogin: false,
          intact: false,
          referer: referer,
          userAgent: userAgent,
        );
      }
    } else {
      throw res.toString();
    }
  }

  /// 把本次实际选中的画质写入 entry（typeTag / videoQuality / 清晰度描述）。
  /// 注意：不改写 entry.preferedVideoQuality —— 它始终保留用户最初请求的画质（如 125 HDR）。
  /// 解锁流首次合并失败会回退到低画质（如 80），若把偏好改成低画质并持久化，
  /// 重试时 getVideoUrl 就会永远按低画质去合并/选轨；而实际下载画质由 typeTag 记录，
  /// 离线播放按 typeTag 目录找文件，与 preferedVideoQuality 无关。
  static void applySelectedVideoQuality(
    BiliDownloadEntryInfo entry, {
    required int targetQuality,
    required String description,
  }) {
    entry
      ..typeTag = targetQuality.toString()
      ..videoQuality = targetQuality
      ..qualityPithyDescription = description;
  }
}
