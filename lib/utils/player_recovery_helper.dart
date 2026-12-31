import 'package:PiliPlus/models/video/play/url.dart';

/// 多 CDN 自动修复（L2/L3）的纯逻辑工具：不依赖 Hive/Pref，可直接单测。
abstract final class PlayerRecoveryHelper {
  static const int maxL2Rounds = 3;

  /// 未发生 onStreamHealthy 之前，累计 L2 轮次是否还能再执行一轮。
  static bool canRunL2Round(int repairRound, {int maxRounds = maxL2Rounds}) =>
      repairRound < maxRounds;

  /// 本次 L2 调用内第 [localAttempt]（0 起）轮的延迟秒数：0/5/15，412 额外 +25s。
  static int l2DelaySecondsForLocalAttempt(
    int localAttempt, {
    required bool is412,
  }) {
    const base = <int>[0, 5, 15];
    final idx = localAttempt.clamp(0, base.length - 1);
    return base[idx] + (is412 && localAttempt > 0 ? 25 : 0);
  }

  static bool sameStringSet(Set<String> a, Set<String> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (final e in a) {
      if (!b.contains(e)) return false;
    }
    return true;
  }

  static VideoItem _cloneVideo(VideoItem v) => VideoItem(
    id: v.id,
    baseUrl: v.baseUrl,
    backupUrl: v.backupUrl == null ? null : List<String>.of(v.backupUrl!),
    bandWidth: v.bandWidth,
    mimeType: v.mimeType,
    codecs: v.codecs,
    width: v.width,
    height: v.height,
    frameRate: v.frameRate,
    sar: v.sar,
    startWithSap: v.startWithSap,
    segmentBase: v.segmentBase,
    codecid: v.codecid,
    isUnlockStream: v.isUnlockStream,
    quality: v.quality,
  );

  static AudioItem _cloneAudio(AudioItem a) => AudioItem(
    id: a.id,
    baseUrl: a.baseUrl,
    backupUrl: a.backupUrl == null ? null : List<String>.of(a.backupUrl!),
    bandWidth: a.bandWidth,
    mimeType: a.mimeType,
    codecs: a.codecs,
    codecid: a.codecid,
    isUnlockStream: a.isUnlockStream,
    quality: a.quality,
  );

  static FormatItem _cloneFormat(FormatItem f) => FormatItem(
    quality: f.quality,
    format: f.format,
    newDesc: f.newDesc,
    displayDesc: f.displayDesc,
    codecs: f.codecs == null ? null : List<String>.of(f.codecs!),
  );

  static Map<int, List<AudioItem>>? _cloneBackups(
    Map<int, List<AudioItem>>? src,
  ) {
    if (src == null) return null;
    return {
      for (final e in src.entries)
        e.key: [for (final a in e.value) _cloneAudio(a)],
    };
  }

  /// 深拷贝会被 mergeIntoPlayUrl 修改的字段（避免在途请求晚返回污染共享 data）。
  /// 注意不能用 fromJson：JSON 不含 httpAudioBackups 且 fromJson 会丢 isUnlockStream。
  static PlayUrlModel cloneForMerge(PlayUrlModel src) {
    final model = PlayUrlModel(
      quality: src.quality,
      timeLength: src.timeLength,
      acceptQuality: src.acceptQuality == null
          ? null
          : List<int>.of(src.acceptQuality!),
      supportFormats: src.supportFormats == null
          ? null
          : [for (final f in src.supportFormats!) _cloneFormat(f)],
      dash: src.dash == null
          ? null
          : (Dash(duration: src.dash!.duration)
              ..video = src.dash!.video == null
                  ? null
                  : [for (final v in src.dash!.video!) _cloneVideo(v)]
              ..audio = src.dash!.audio == null
                  ? null
                  : [for (final a in src.dash!.audio!) _cloneAudio(a)]),
    );
    model.httpAudioBackups = _cloneBackups(src.httpAudioBackups);
    return model;
  }

  /// gen 校验通过后同步把解锁合并副本写回共享 data（纯内存同步操作，不被 await 打断）。
  static void commitUnlockCopy(PlayUrlModel target, PlayUrlModel scratch) {
    final dash = target.dash ??= Dash(
      duration: scratch.timeLength ?? target.timeLength ?? 0,
    );
    dash
      ..video = scratch.dash?.video == null
          ? null
          : List<VideoItem>.of(scratch.dash!.video!)
      ..audio = scratch.dash?.audio == null
          ? null
          : List<AudioItem>.of(scratch.dash!.audio!);
    target.acceptQuality = scratch.acceptQuality == null
        ? null
        : List<int>.of(scratch.acceptQuality!);
    target
      ..supportFormats = scratch.supportFormats
      ..httpAudioBackups = _cloneBackups(scratch.httpAudioBackups);
  }

  /// HTTP 重拉恢复：只替换同 targetQn 的非解锁视频项并同步同源 HTTP 音轨。
  /// 先构造全部新列表再一次性写回；若 fresh 无 targetQn 非解锁流，返回 false 且绝不改 data。
  static bool mergeHttpTargetQuality(
    PlayUrlModel data,
    PlayUrlModel fresh, {
    required int targetQn,
  }) {
    final dash = data.dash;
    final existingVideos = dash?.video;
    if (dash == null || existingVideos == null) return false;
    final targetItems = (fresh.dash?.video ?? const <VideoItem>[])
        .where((v) => !v.isUnlockStream && v.id == targetQn)
        .toList();
    if (targetItems.isEmpty) return false;

    final seenKeys = <String>{};
    final newVideos = <VideoItem>[
      for (final v in existingVideos)
        if (v.isUnlockStream || v.id != targetQn)
          if (seenKeys.add('${v.id}:${v.codecid}')) v,
      for (final v in targetItems)
        if (seenKeys.add('${v.id}:${v.codecid}')) v,
    ]..sort((a, b) => b.id.compareTo(a.id));

    final freshAudios = (fresh.dash?.audio ?? const <AudioItem>[])
        .where((a) => !a.isUnlockStream)
        .toList();
    Map<int, List<AudioItem>>? newBackups;
    List<AudioItem>? newAudios;
    if (freshAudios.isNotEmpty) {
      final freshIds = freshAudios.map((a) => a.id).toSet();
      newBackups =
          _cloneBackups(data.httpAudioBackups) ?? <int, List<AudioItem>>{};
      for (final id in freshIds) {
        newBackups[id] = [
          for (final a in freshAudios)
            if (a.id == id) _cloneAudio(a),
        ];
      }
      newAudios = <AudioItem>[
        for (final a in dash.audio ?? const <AudioItem>[])
          if (a.isUnlockStream || !freshIds.contains(a.id)) a,
        ...freshAudios,
      ]..sort((a, b) => b.id.compareTo(a.id));
    }

    final newAccept = <int>{...?data.acceptQuality, targetQn}.toList()
      ..sort((a, b) => b.compareTo(a));

    // 同步写回，字段全部就绪后一次性替换
    dash.video = newVideos;
    if (newAudios != null) {
      dash.audio = newAudios;
      data.httpAudioBackups = newBackups;
    }
    data.acceptQuality = newAccept;
    return true;
  }
}
