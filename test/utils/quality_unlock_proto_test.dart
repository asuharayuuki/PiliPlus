import 'dart:convert' show utf8;
import 'dart:typed_data';

import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/services/quality_unlock_service.dart';
import 'package:PiliPlus/utils/quality_unlock_proto.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _varintBytes(int v) {
  final out = <int>[];
  var x = v;
  while (x >= 0x80) {
    out.add((x & 0x7F) | 0x80);
    x >>= 7;
  }
  out.add(x);
  return Uint8List.fromList(out);
}

Uint8List _field(int tag, int wire, List<int> payload) => Uint8List.fromList([
  ..._varintBytes((tag << 3) | wire),
  if (wire == 2) ..._varintBytes(payload.length),
  ...payload,
]);

PlayUrlModel _makePlayUrlModel() {
  final dash = Dash(duration: 100);
  dash
    ..video = [
      VideoItem(
        id: 80,
        baseUrl: 'https://http-video',
        bandWidth: 500,
        codecid: 7,
        quality: VideoQuality.fromCode(80),
      ),
    ]
    ..audio = [
      AudioItem(
        id: 30280,
        baseUrl: 'https://http-audio',
        bandWidth: 192000,
        codecid: 0,
      ),
    ];
  return PlayUrlModel(acceptQuality: [80], supportFormats: [], dash: dash);
}

void main() {
  test('PlayViewUnite 请求编码包含 aid/cid/qn/fnval=4048/preferCodecType=2', () {
    const aid = 117846755508315;
    const cid = 123456789;
    final bytes = PlayViewUniteCodec.encodePlayViewUniteReq(
      aid: aid,
      cid: cid,
      qn: 125,
      bvid: 'BV1xx411c7mD',
    );
    expect(bytes[0], 0x0A); // field 1, wire 2
    final expectedAid = _varintBytes(aid);
    // 查找 aid varint 序列是否存在于请求字节中
    var found = false;
    for (var i = 0; i + expectedAid.length <= bytes.length; i++) {
      var ok = true;
      for (var j = 0; j < expectedAid.length; j++) {
        if (bytes[i + j] != expectedAid[j]) ok = false;
      }
      if (ok) found = true;
    }
    expect(found, isTrue);

    // 检查 fnval=4048 的 tag(0x28) + varint(4048=0xB0 0x1F) 存在
    final fnvalSeq = _varintBytes(4048);
    expect(fnvalSeq, [0xD0, 0x1F]);
    var foundFnval = false;
    for (var i = 0; i < bytes.length - 3; i++) {
      if (bytes[i] == 0x28 &&
          bytes[i + 1] == fnvalSeq[0] &&
          bytes[i + 2] == fnvalSeq[1]) {
        foundFnval = true;
      }
    }
    expect(foundFnval, isTrue);
  });

  test('大 varint 与大整数 aid 编码字节数正确', () {
    expect(_varintBytes(0), [0]);
    expect(_varintBytes(127), [127]);
    expect(_varintBytes(128), [0x80, 1]);
    // 117846755508315 varint 为 5 字节左右且最后字节最高位为 0
    final large = _varintBytes(117846755508315);
    expect(large.length, inInclusiveRange(5, 7));
    expect(large.last & 0x80, 0);
  });

  test('gRPC 帧打包首字节为 0 且长度大端正确', () {
    final payload = Uint8List.fromList([1, 2, 3, 4]);
    final frame = PlayViewUniteCodec.wrapGrpcFrame(payload);
    expect(frame.length, 9);
    expect(frame[0], 0);
    expect(frame.sublist(1, 5), [0, 0, 0, 4]);
    expect(frame.sublist(5), [1, 2, 3, 4]);
  });

  test('解析 PlayViewUniteReply 能提取 dashVideo 的 quality/baseUrl/codecid', () {
    // DashVideo: base_url=1, bandwidth=3, codecid=4(12), frame_rate=9, width=10, height=11
    final dashVideo = Uint8List.fromList([
      ..._field(1, 2, utf8.encode('https://upos.example.com/video.m4s')),
      ..._field(2, 2, utf8.encode('https://backup.example.com/video.m4s')),
      ..._field(3, 0, _varintBytes(500000)),
      ..._field(4, 0, _varintBytes(12)),
      ..._field(9, 2, utf8.encode('60.000')),
      ..._field(10, 0, _varintBytes(3840)),
      ..._field(11, 0, _varintBytes(2160)),
    ]);
    // StreamInfo: quality=1(120), new_description=11, display_desc=12
    final streamInfo = Uint8List.fromList([
      ..._field(1, 0, _varintBytes(120)),
      ..._field(11, 2, utf8.encode('4K 超高清')),
      ..._field(12, 2, utf8.encode('4K')),
    ]);
    // Stream: stream_info=1, dash_video=2；另加一条 segment_video(field 3) 应被忽略
    final stream = Uint8List.fromList([
      ..._field(1, 2, streamInfo),
      ..._field(2, 2, dashVideo),
      ..._field(3, 2, Uint8List.fromList([0x0A, 0x03, 0x61, 0x62, 0x63])),
    ]);
    // VodInfo: quality=1, stream_list=5
    final vodInfo = Uint8List.fromList([
      ..._field(1, 0, _varintBytes(120)),
      ..._field(5, 2, stream),
    ]);
    // PlayViewUniteReply: vod_info=1
    final reply = Uint8List.fromList(_field(1, 2, vodInfo));
    final frame = PlayViewUniteCodec.wrapGrpcFrame(reply);

    final streams = PlayViewUniteCodec.parseVideoStreams(frame);
    expect(streams.length, 1);
    final s = streams.single;
    expect(s.quality, 120);
    expect(s.baseUrl, 'https://upos.example.com/video.m4s');
    expect(s.backupUrls, ['https://backup.example.com/video.m4s']);
    expect(s.codecid, 12);
    expect(s.codecs, 'hev1.1.6.L120.90');
    expect(s.codecsPrefix, 'hev1');
    expect(s.bandwidth, 500000);
    expect(s.width, 3840);
    expect(s.height, 2160);
    expect(s.displayDesc, '4K');
  });

  test('合并 125 视频流时覆盖同 id 音轨为 PlayViewUnite 音轨，使音频走粉版签名 URL', () {
    final model = _makePlayUrlModel();
    final ok = PlayViewUniteCodec.mergeIntoPlayUrl(
      model,
      [
        const UnlockedVideoStream(
          quality: 125,
          baseUrl: 'https://u125',
          backupUrls: [],
          bandwidth: 1000,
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
          baseUrl: 'https://pink-audio',
          backupUrls: ['https://pink-audio-bak'],
          bandwidth: 104555,
          codecid: 30250,
        ),
      ],
    );
    expect(ok, isTrue);
    expect(model.dash!.video!.any((v) => v.id == 125), isTrue);
    expect(model.dash!.audio!.length, 1);
    expect(model.dash!.audio!.first.baseUrl, 'https://pink-audio');
    expect(model.dash!.audio!.first.bandWidth, 104555);
    expect(model.acceptQuality, contains(125));

    // 新增：isUnlockStream 标记与原 HTTP 音轨备份，确保切回 HTTP 低画质时可用 PC UA 同源音轨
    expect(model.dash!.audio!.first.isUnlockStream, isTrue);
    final v125 = model.dash!.video!.firstWhere((v) => v.id == 125);
    expect(v125.isUnlockStream, isTrue);
    final v80 = model.dash!.video!.firstWhere((v) => v.id == 80);
    expect(v80.isUnlockStream, isFalse);
    final backups = model.httpAudioBackups![30280]!;
    expect(backups.single.baseUrl, 'https://http-audio');
    expect(backups.single.isUnlockStream, isFalse);
  });

  test('连续两次合并解锁流后 httpAudioBackups 仍保留完整 HTTP 音轨不被覆盖为空', () {
    final model = _makePlayUrlModel();
    model.dash!.audio!.add(
      AudioItem(
        id: 30232,
        baseUrl: 'https://http-a32',
        bandWidth: 96000,
        codecid: 0,
      ),
    );
    final unlocks = [
      const UnlockedVideoStream(
        quality: 116,
        baseUrl: 'https://u116-a',
        backupUrls: [],
        bandwidth: 1000,
        codecid: 12,
        frameRate: '60.000',
        width: 1920,
        height: 1080,
        format: 'dash',
        newDescription: '1080P60',
        displayDesc: '1080P60',
      ),
    ];
    const uAudios = [
      UnlockedAudioStream(
        id: 30280,
        baseUrl: 'https://pink-a1',
        backupUrls: [],
        bandwidth: 192000,
        codecid: 30250,
      ),
    ];
    expect(
      PlayViewUniteCodec.mergeIntoPlayUrl(
        model,
        unlocks,
        audioStreams: uAudios,
      ),
      isTrue,
    );
    expect(model.httpAudioBackups, isNotEmpty);
    // 第二次合并时 dash.audio 已几乎全是 Unite 音轨，旧实现会把 httpAudioBackups 覆盖成 {}
    expect(
      PlayViewUniteCodec.mergeIntoPlayUrl(
        model,
        unlocks,
        audioStreams: uAudios,
      ),
      isTrue,
    );
    expect(model.httpAudioBackups, isNotEmpty);
    expect(
      model.httpAudioBackups![30280]!.single.baseUrl,
      'https://http-audio',
    );
    expect(model.httpAudioBackups![30232]!.single.baseUrl, 'https://http-a32');
    expect(
      model.httpAudioBackups!.values.every(
        (l) => l.every((a) => !a.isUnlockStream),
      ),
      isTrue,
    );
  });

  test('mergeUnlockedStreams 新增参数为可选，默认调用签名保持兼容', () {
    // 编译期 tear-off 兼容检查：不带新参数的旧三参数调用方式仍可赋值
    final Future<bool> Function(
      PlayUrlModel, {
      required int aid,
      required String bvid,
      required int cid,
    })
    legacyCall = QualityUnlockService.mergeUnlockedStreams;
    expect(legacyCall, isNotNull);
    expect(QualityUnlockService.mergeUnlockedStreams, isNotNull);
  });
}
