import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/utils/player_recovery_helper.dart';
import 'package:PiliPlus/utils/quality_unlock_proto.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';

PlayUrlModel _baseModel() {
  final dash = Dash(duration: 100000)
    ..video = [
      VideoItem(
        id: 125,
        baseUrl: 'https://u125-old',
        codecid: 12,
        codecs: 'hev1.1.6.L120.90',
        isUnlockStream: true,
        quality: VideoQuality.fromCode(125),
      ),
      VideoItem(
        id: 80,
        baseUrl: 'https://http80-old',
        codecid: 7,
        codecs: 'avc1.640028',
        isUnlockStream: false,
        quality: VideoQuality.fromCode(80),
      ),
    ]
    ..audio = [
      AudioItem(id: 30280, baseUrl: 'https://pink-a-old', isUnlockStream: true),
      AudioItem(
        id: 30280,
        baseUrl: 'https://http-a-old',
        isUnlockStream: false,
      ),
    ];
  return PlayUrlModel(
      acceptQuality: [125, 80],
      supportFormats: [
        FormatItem(quality: 80, codecs: ['avc1']),
      ],
      dash: dash,
    )
    ..httpAudioBackups = {
      30280: [
        AudioItem(
          id: 30280,
          baseUrl: 'https://http-a-old',
          isUnlockStream: false,
        ),
      ],
    };
}

String _snapshot(PlayUrlModel m) {
  final v = (m.dash?.video ?? [])
      .map((e) => '${e.id}:${e.baseUrl}:${e.isUnlockStream}')
      .join('|');
  final a = (m.dash?.audio ?? [])
      .map((e) => '${e.id}:${e.baseUrl}:${e.isUnlockStream}')
      .join('|');
  final b = (m.httpAudioBackups ?? {}).entries
      .map((e) => '${e.key}:${e.value.map((x) => x.baseUrl).join(',')}')
      .join('|');
  return 'v=[$v];a=[$a];b=[$b];q=${m.acceptQuality}';
}

void main() {
  test('L2 轮次上限：健康前累计最多 3 轮，再次失败必进 L3 而不重置回 0', () {
    expect(PlayerRecoveryHelper.canRunL2Round(0), isTrue);
    expect(PlayerRecoveryHelper.canRunL2Round(1), isTrue);
    expect(PlayerRecoveryHelper.canRunL2Round(2), isTrue);
    expect(PlayerRecoveryHelper.canRunL2Round(3), isFalse);
    expect(PlayerRecoveryHelper.canRunL2Round(5), isFalse);

    // 模拟：每次 L2 都重开但从未 onStreamHealthy，玩家 <2s 再次 403 触发 _handleStreamExhausted
    var repairRound = 0;
    var totalL2Attempts = 0;
    var l3Calls = 0;
    for (var entry = 0; entry < 4; entry++) {
      if (!PlayerRecoveryHelper.canRunL2Round(repairRound)) {
        l3Calls++;
        break;
      }
      var localAttempt = 0;
      while (PlayerRecoveryHelper.canRunL2Round(repairRound)) {
        repairRound++;
        totalL2Attempts++;
        expect(
          PlayerRecoveryHelper.l2DelaySecondsForLocalAttempt(
            localAttempt,
            is412: false,
          ),
          lessThanOrEqualTo(15),
        );
        localAttempt++;
      }
      // L2 3 轮耗尽 → 立即 L3；若 L3 流又失败再次进入则上方入口上限拦截，不再进 L2
      l3Calls++;
      if (l3Calls >= 1) break;
    }
    expect(totalL2Attempts, 3);
    expect(repairRound, 3);
    // 再次失败进入：直接判 canRunL2Round==false 走 L3
    expect(PlayerRecoveryHelper.canRunL2Round(repairRound), isFalse);

    expect(
      PlayerRecoveryHelper.l2DelaySecondsForLocalAttempt(0, is412: false),
      0,
    );
    expect(
      PlayerRecoveryHelper.l2DelaySecondsForLocalAttempt(1, is412: false),
      5,
    );
    expect(
      PlayerRecoveryHelper.l2DelaySecondsForLocalAttempt(2, is412: false),
      15,
    );
    expect(
      PlayerRecoveryHelper.l2DelaySecondsForLocalAttempt(1, is412: true),
      30,
    );
    expect(
      PlayerRecoveryHelper.l2DelaySecondsForLocalAttempt(2, is412: true),
      40,
    );
  });

  test('HTTP 重拉无 targetQn 时 data 完全不被污染（不提前合并音轨/不扩档位）', () {
    final data = _baseModel();
    final before = _snapshot(data);
    final fresh = PlayUrlModel(
      acceptQuality: [64],
      dash: (Dash(duration: 100000)
        ..video = [
          VideoItem(
            id: 64,
            baseUrl: 'https://other-64',
            codecid: 7,
            quality: VideoQuality.fromCode(64),
          ),
        ]
        ..audio = [
          AudioItem(
            id: 30280,
            baseUrl: 'https://new-http-a',
            isUnlockStream: false,
          ),
        ]),
    );
    final ok = PlayerRecoveryHelper.mergeHttpTargetQuality(
      data,
      fresh,
      targetQn: 80,
    );
    expect(ok, isFalse);
    expect(_snapshot(data), before);
  });

  test('HTTP 有 targetQn 时只替换同档非解锁视频，同源更新 HTTP 音轨且保留 Unite 音轨', () {
    final data = _baseModel();
    final fresh = PlayUrlModel(
      dash: (Dash(duration: 100000)
        ..video = [
          VideoItem(
            id: 80,
            baseUrl: 'https://http80-new',
            codecid: 7,
            isUnlockStream: false,
            quality: VideoQuality.fromCode(80),
          ),
          VideoItem(
            id: 64,
            baseUrl: 'https://fresh64',
            codecid: 7,
            isUnlockStream: false,
            quality: VideoQuality.fromCode(64),
          ),
        ]
        ..audio = [
          AudioItem(
            id: 30280,
            baseUrl: 'https://http-a-new',
            isUnlockStream: false,
          ),
        ]),
    );
    final ok = PlayerRecoveryHelper.mergeHttpTargetQuality(
      data,
      fresh,
      targetQn: 80,
    );
    expect(ok, isTrue);
    final v80 = data.dash!.video!
        .where((v) => v.id == 80 && !v.isUnlockStream)
        .toList();
    expect(v80.length, 1);
    expect(v80.single.baseUrl, 'https://http80-new');
    // 解锁 125 流保留；fresh 里的 64 不会被乱合并/乱扩 acceptQuality
    expect(
      data.dash!.video!.any(
        (v) =>
            v.id == 125 && v.isUnlockStream && v.baseUrl == 'https://u125-old',
      ),
      isTrue,
    );
    expect(data.dash!.video!.any((v) => v.id == 64), isFalse);
    expect(data.acceptQuality, [125, 80]);
    // Unite 音轨保留，HTTP 音轨与 httpAudioBackups 更新为新 URL
    expect(
      data.dash!.audio!.any(
        (a) => a.isUnlockStream && a.baseUrl == 'https://pink-a-old',
      ),
      isTrue,
    );
    expect(data.httpAudioBackups![30280]!.single.baseUrl, 'https://http-a-new');
  });

  test(
    'cloneForMerge 保留 isUnlockStream/httpAudioBackups 且隔离原地修改，gen 通过后才写回',
    () {
      final data = _baseModel();
      final before = _snapshot(data);
      final scratch = PlayerRecoveryHelper.cloneForMerge(data);
      expect(scratch.httpAudioBackups, isNotNull);
      expect(scratch.dash!.video!.first.isUnlockStream, isTrue);

      // 模拟在途 mergeUnlockedStreams 在副本上原地修改（及修改 FormatItem.codecs）
      PlayViewUniteCodec.mergeIntoPlayUrl(
        scratch,
        [
          const UnlockedVideoStream(
            quality: 125,
            baseUrl: 'https://u125-new',
            backupUrls: [],
            bandwidth: 2000,
            codecid: 12,
            frameRate: '60.000',
            width: 1920,
            height: 1080,
            format: 'dash',
            newDescription: 'HDR',
            displayDesc: 'HDR',
          ),
        ],
        audioStreams: [
          const UnlockedAudioStream(
            id: 30280,
            baseUrl: 'https://pink-a-new',
            backupUrls: [],
            bandwidth: 128000,
            codecid: 30250,
          ),
        ],
      );
      scratch.supportFormats!.first.codecs = ['modified-only-in-scratch'];
      // 未 commit 前共享 data 完全不变（即使 gen 随后失效直接丢弃也不会污染）
      expect(_snapshot(data), before);
      expect(data.supportFormats!.first.codecs, ['avc1']);
      expect(
        PlayerRecoveryHelper.sameStringSet(
          {'https://u125-new'},
          {'https://u125-old'},
        ),
        isFalse,
      );

      // gen 校验通过后同步写回
      PlayerRecoveryHelper.commitUnlockCopy(data, scratch);
      expect(
        data.dash!.video!.any(
          (v) =>
              v.id == 125 &&
              v.isUnlockStream &&
              v.baseUrl == 'https://u125-new',
        ),
        isTrue,
      );
      expect(
        data.httpAudioBackups![30280]!.single.baseUrl,
        'https://http-a-old',
      );
    },
  );

  test('官方 UPOS host 非 /upgcxcode 路径也不算 PCDN，端口仍按 UPOS 规范化', () {
    const u = 'https://upos-sz-mirrorali.bilivideo.com:4483/custom/v.m4s?x=1';
    expect(VideoUtils.isPcdnUrl(u), isFalse);
    final got = VideoUtils.getCdnUrl([u], defaultCDNService: CDNService.ali);
    expect(got.contains(':4483'), isFalse);
  });
}
