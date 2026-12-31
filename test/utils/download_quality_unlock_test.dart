import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/download.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/models_new/download/bili_download_media_file_info.dart';
import 'package:PiliPlus/services/download/download_manager.dart';
import 'package:PiliPlus/utils/quality_unlock_proto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('解锁下载 qn 选择：会员高画质档走单 qn，普通画质走默认合并 null', () {
    for (final q in [112, 116, 120, 125, 126, 127, 129]) {
      expect(DownloadHttp.unlockSingleQn(q), q);
    }
    for (final q in [0, 16, 32, 64, 74, 80, 100]) {
      expect(DownloadHttp.unlockSingleQn(q), isNull);
    }
  });

  test('解锁流 header 用粉版 UA 且不带 Referer；普通 HTTP 流用 PC UA + B站 Referer', () {
    final unlockH = DownloadHttp.headersForStream(true);
    expect(unlockH['user-agent'], PlayViewUniteCodec.pinkUa);
    expect(unlockH.containsKey('referer'), isFalse);

    final httpH = DownloadHttp.headersForStream(false);
    expect(httpH['user-agent'], BrowserUa.pc);
    expect(httpH['referer'], 'https://www.bilibili.com/');
  });

  test('Unite 视频 + Unite 音轨：候选与 Type2 headers 均为粉版无 Referer', () {
    final dash = Dash(duration: 100000)
      ..video = [
        VideoItem(
          id: 116,
          baseUrl: 'https://unite-v',
          codecid: 12,
          isUnlockStream: true,
          quality: VideoQuality.fromCode(116),
        ),
      ]
      ..audio = [
        AudioItem(id: 30280, baseUrl: 'https://unite-a', isUnlockStream: true),
        AudioItem(
          id: 30232,
          baseUrl: 'https://http-a32',
          isUnlockStream: false,
        ),
      ];
    final model = PlayUrlModel(
      dash: dash,
      acceptQuality: [116],
      supportFormats: [],
    );
    final res = DownloadHttp.audioCandidatesFor(model, isUnlockVideo: true);
    expect(res.isUnlockAudio, isTrue);
    expect(res.candidates.length, 1);
    expect(res.candidates.single.baseUrl, 'https://unite-a');

    final vh = DownloadHttp.headersForStream(true);
    final ah = DownloadHttp.headersForStream(
      res.candidates.single.isUnlockStream,
    );
    final t2 = Type2(
      video: [
        Type2File(
          id: 116,
          baseUrl: 'https://unite-v',
          bandwidth: 1,
          codecid: 12,
          size: 0,
          md5: '',
          noRexcode: false,
        ),
      ],
      userAgent: vh['user-agent'],
      referer: vh['referer'] ?? '',
      videoHeaders: vh,
      audioHeaders: ah,
    );
    expect(t2.videoHttpHeader.containsKey('referer'), isFalse);
    expect(t2.audioHttpHeader, ah);
    expect(t2.audioHttpHeader.containsKey('referer'), isFalse);

    // JSON 序列化/反序列化后 headers 不丢失
    final restored = Type2.fromJson(t2.toJson());
    expect(restored.videoHttpHeader, vh);
    expect(restored.audioHttpHeader, ah);
  });

  test('Unite 视频 + 回退 HTTP 音轨：音轨候选与请求头切回 PC UA + Referer', () {
    final httpBackup = AudioItem(
      id: 30280,
      baseUrl: 'https://http-a',
      isUnlockStream: false,
    );
    final dash = Dash(duration: 100000)
      ..video = []
      ..audio = [
        AudioItem(id: 30280, baseUrl: 'https://unite-a', isUnlockStream: true),
      ];
    final model =
        PlayUrlModel(dash: dash, acceptQuality: [116], supportFormats: [])
          ..httpAudioBackups = {
            30280: [httpBackup],
          };
    // 当没有 Unite 音轨时回退 HTTP：构造只有 HTTP 音轨的场景
    model.dash!.audio = [httpBackup];
    final res = DownloadHttp.audioCandidatesFor(model, isUnlockVideo: true);
    expect(res.isUnlockAudio, isFalse);
    expect(res.candidates.single.baseUrl, 'https://http-a');
    final ah = DownloadHttp.headersForStream(
      res.candidates.single.isUnlockStream,
    );
    expect(ah['user-agent'], BrowserUa.pc);
    expect(ah['referer'], isNotNull);
    final vh = DownloadHttp.headersForStream(true);
    final t2 = Type2(
      video: [
        Type2File(
          id: 116,
          baseUrl: 'https://unite-v',
          bandwidth: 1,
          codecid: 12,
          size: 0,
          md5: '',
          noRexcode: false,
        ),
      ],
      videoHeaders: vh,
      audioHeaders: ah,
    );
    expect(t2.videoHttpHeader['user-agent'], PlayViewUniteCodec.pinkUa);
    expect(t2.videoHttpHeader.containsKey('referer'), isFalse);
    expect(t2.audioHttpHeader['user-agent'], BrowserUa.pc);
    expect(t2.audioHttpHeader['referer'], 'https://www.bilibili.com/');
  });

  test('普通 HTTP 视频优先从 httpAudioBackups 选音轨；空备份列表不被误填', () {
    final httpA = AudioItem(
      id: 30232,
      baseUrl: 'https://http-a32',
      isUnlockStream: false,
    );
    final model =
        PlayUrlModel(
            dash: Dash(
              duration: 100000,
              audio: [
                AudioItem(
                  id: 30280,
                  baseUrl: 'https://unite-a80',
                  isUnlockStream: true,
                ),
              ],
            ),
          )
          ..httpAudioBackups = {
            30232: [httpA],
          };
    final res = DownloadHttp.audioCandidatesFor(model, isUnlockVideo: false);
    expect(res.candidates.single.baseUrl, 'https://http-a32');

    final emptyModel = PlayUrlModel(
      dash: Dash(
        duration: 100000,
        audio: [
          AudioItem(
            id: 30280,
            baseUrl: 'https://unite-a80',
            isUnlockStream: true,
          ),
        ],
      ),
    )..httpAudioBackups = {};
    final res2 = DownloadHttp.audioCandidatesFor(
      emptyModel,
      isUnlockVideo: false,
    );
    // backups 明确为空 Map 时（而非 null 未备份），httpAudios 为空则回退现有 dash.audio
    expect(res2.candidates.length, 1);
  });

  test('Type2 旧版 JSON 无独立 headers 时回退 httpHeader；range 请求头不被覆盖', () {
    final t2 = Type2(
      video: [
        Type2File(
          id: 80,
          baseUrl: 'u',
          bandwidth: 1,
          codecid: 7,
          size: 0,
          md5: '',
          noRexcode: false,
        ),
      ],
      userAgent: 'UA',
      referer: 'https://www.bilibili.com/',
    );
    expect(Type2.fromJson(t2.toJson()).videoHttpHeader, {
      'referer': 'https://www.bilibili.com/',
      'user-agent': 'UA',
    });

    final reqH = DownloadManager.buildRequestHeaders({
      'user-agent': 'x',
      'range': 'bytes=0-9',
    }, 500);
    expect(reqH['range'], 'bytes=500-');
    expect(reqH['user-agent'], 'x');
    expect(reqH['accept-encoding'], 'identity');
  });
}
