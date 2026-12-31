import 'dart:convert';
import 'dart:io';

import 'package:PiliPlus/http/download.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/video_decode_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/models_new/download/bili_download_entry_info.dart';
import 'package:PiliPlus/services/download/download_service.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

PlayUrlModel _playUrl(List<int> videoIds) => PlayUrlModel.fromJson({
  'dash': {
    'duration': 0,
    'video': [
      for (final id in videoIds)
        {'id': id, 'codecs': VideoDecodeFormatType.AV1.codes.first},
    ],
  },
  'accept_quality': videoIds,
  'support_formats': [
    for (final id in videoIds)
      {'quality': id, 'codecs': VideoDecodeFormatType.AV1.codes},
  ],
});

BiliDownloadEntryInfo _entry() => BiliDownloadEntryInfo(
  isCompleted: false,
  totalBytes: 0,
  downloadedBytes: 0,
  title: 'HDR 测试视频',
  typeTag: '${VideoQuality.hdr.code}',
  cover: 'https://example.invalid/cover.jpg',
  preferedVideoQuality: VideoQuality.hdr.code,
  preferedAudioQuality: AudioQuality.k192.code,
  guessedTotalBytes: 0,
  totalTimeMilli: 0,
  danmakuCount: 0,
  avid: 1,
  bvid: 'BV1xx411c7mD',
  pageData: PageInfo(cid: 1001, page: 1, hasAlias: false, tid: 0),
);

/// 复刻 getVideoUrl 里的选轨 + 写回逻辑：按 entry.preferedVideoQuality 选轨，
/// 再用 DownloadHttp.applySelectedVideoQuality 写入本次实际画质。
int _resolveAndApply(BiliDownloadEntryInfo entry, PlayUrlModel playUrl) {
  final result = VideoUtils.findTargetVideo(
    playUrl.dash!.video!,
    entry.preferedVideoQuality,
    playUrl.acceptQuality,
    playUrl.supportFormats!,
    [VideoDecodeFormatType.AV1],
  );
  final targetQuality = result.$1;
  DownloadHttp.applySelectedVideoQuality(
    entry,
    targetQuality: targetQuality,
    description:
        result.$2.displayDesc ?? VideoQuality.fromCode(targetQuality).shortDesc,
  );
  return targetQuality;
}

void main() {
  test('首次 merge 失败回退 80 后不改写偏好；重试 merge 成功仍能选回 125 HDR', () {
    final entry = _entry();
    expect(entry.preferedVideoQuality, VideoQuality.hdr.code);

    // 第一次：解锁流合并失败（超时/异常），服务端只有 80/64 的 HTTP 流
    final firstAttempt = _playUrl([
      VideoQuality.high1080.code,
      VideoQuality.high720.code,
    ]);
    expect(_resolveAndApply(entry, firstAttempt), VideoQuality.high1080.code);
    // 实际下载画质记录为 80，但用户偏好仍然是 125 HDR
    expect(entry.typeTag, '80');
    expect(entry.videoQuality, VideoQuality.high1080.code);
    expect(entry.preferedVideoQuality, VideoQuality.hdr.code);
    expect(entry.qualityPithyDescription, '1080P');

    // 持久化到 entry.json 后再读回（模拟 App 重启/重试点重试）
    final persisted =
        jsonDecode(jsonEncode(entry.toJson())) as Map<String, dynamic>;
    expect(persisted['prefered_video_quality'], VideoQuality.hdr.code);
    expect(persisted['type_tag'], '80');
    expect(persisted['video_quality'], VideoQuality.high1080.code);
    final restored = BiliDownloadEntryInfo.fromJson(persisted, '/tmp/entry');

    // 第二次：重试时 merge 成功，解锁流里出现 125 HDR
    final retry = _playUrl([
      VideoQuality.hdr.code,
      VideoQuality.high1080.code,
      VideoQuality.high720.code,
    ]);
    expect(_resolveAndApply(restored, retry), VideoQuality.hdr.code);
    expect(restored.typeTag, '125');
    expect(restored.videoQuality, VideoQuality.hdr.code);
    expect(restored.preferedVideoQuality, VideoQuality.hdr.code);

    // 持久化后的字段同样一致
    final retryJson =
        jsonDecode(jsonEncode(restored.toJson())) as Map<String, dynamic>;
    expect(retryJson['prefered_video_quality'], VideoQuality.hdr.code);
    expect(retryJson['type_tag'], '125');
    expect(retryJson['video_quality'], VideoQuality.hdr.code);
  });

  test('回退 80 后再次 merge 失败仍能按 125 偏好选轨（不会把偏好降成 80）', () {
    final entry = _entry();
    final onlyLow = _playUrl([
      VideoQuality.high1080.code,
      VideoQuality.high720.code,
    ]);
    expect(_resolveAndApply(entry, onlyLow), VideoQuality.high1080.code);
    expect(_resolveAndApply(entry, onlyLow), VideoQuality.high1080.code);
    expect(entry.preferedVideoQuality, VideoQuality.hdr.code);

    // 116（1080P60）同样不应被回退改写偏好
    final entry116 = _entry()
      ..preferedVideoQuality = VideoQuality.high108060.code;
    expect(
      _resolveAndApply(entry116, _playUrl([VideoQuality.high1080.code])),
      VideoQuality.high1080.code,
    );
    expect(entry116.preferedVideoQuality, VideoQuality.high108060.code);
    expect(
      _resolveAndApply(
        entry116,
        _playUrl([VideoQuality.high108060.code, VideoQuality.high1080.code]),
      ),
      VideoQuality.high108060.code,
    );
    expect(entry116.preferedVideoQuality, VideoQuality.high108060.code);
  });

  test('切换画质时清理旧画质目录（80 分片不会混入 125），同画质保留续传分片', () async {
    final tmp = await Directory.systemTemp.createTemp('dl_quality_dir_test_');
    addTearDown(() async {
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    });

    // 模拟第一次 merge 失败回退到 80：下载了一部分 80 的分片
    final dir80 = Directory(p.join(tmp.path, '80'))..createSync();
    await File(p.join(dir80.path, 'video.m4s'))
        .writeAsString('80-video-fragment');
    await File(p.join(dir80.path, 'audio.m4s'))
        .writeAsString('80-audio-fragment');
    await File(p.join(tmp.path, 'entry.json')).writeAsString('{}');
    await File(p.join(tmp.path, 'cover.jpg')).writeAsString('cover');
    final subDir = Directory(p.join(tmp.path, 'subtitles'))..createSync();
    await File(p.join(subDir.path, 's.subtitle')).writeAsString('sub');

    // 第二次重试 merge 成功 → 实际画质 125：清理其它画质目录
    final deleted = await DownloadService.cleanStaleQualityDirs(
      tmp.path,
      '125',
    );
    expect(deleted, ['80']);
    expect(dir80.existsSync(), isFalse);
    // 非画质目录与 entry 文件不受影响
    expect(File(p.join(tmp.path, 'entry.json')).existsSync(), isTrue);
    expect(File(p.join(tmp.path, 'cover.jpg')).existsSync(), isTrue);
    expect(File(p.join(subDir.path, 's.subtitle')).existsSync(), isTrue);
    // 125 目录是干净的：不存在从 80 继承来的分片
    expect(File(p.join(tmp.path, '125', 'video.m4s')).existsSync(), isFalse);

    // 125 下载中途失败留下分片；同画质再次重试时保留分片续传
    final dir125 = Directory(p.join(tmp.path, '125'))..createSync();
    final part125 = File(p.join(dir125.path, 'video.m4s'));
    await part125.writeAsString('125-part');
    final deleted2 = await DownloadService.cleanStaleQualityDirs(
      tmp.path,
      '125',
    );
    expect(deleted2, isEmpty);
    expect(await part125.readAsString(), '125-part');

    // 若再次回退到 80，125 的残留被清掉，不会把 125 分片当 80 续传
    final deleted3 = await DownloadService.cleanStaleQualityDirs(
      tmp.path,
      '80',
    );
    expect(deleted3, ['125']);
    expect(dir125.existsSync(), isFalse);
  });

  test('isQualityDirName 只认纯数字画质码目录', () {
    expect(DownloadService.isQualityDirName('80'), isTrue);
    expect(DownloadService.isQualityDirName('116'), isTrue);
    expect(DownloadService.isQualityDirName('125'), isTrue);
    expect(DownloadService.isQualityDirName('subtitles'), isFalse);
    expect(DownloadService.isQualityDirName(''), isFalse);
    expect(DownloadService.isQualityDirName('+80'), isFalse);
    expect(DownloadService.isQualityDirName('080'), isFalse);
    expect(DownloadService.isQualityDirName('80 '), isFalse);
  });
}
