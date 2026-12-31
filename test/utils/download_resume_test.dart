import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:PiliPlus/models_new/download/bili_download_entry_info.dart';
import 'package:PiliPlus/services/download/download_manager.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

typedef _Result = ({DownloadStatus status, Object? error});

Dio _testDio() {
  final dio = Dio(
    BaseOptions(responseType: ResponseType.stream, validateStatus: (_) => true),
  );
  // DownloadManager 会把 http:// 规范成 https://（http2https）；
  // 本地测试服务是明文 HTTP，在发请求前把协议改回 http。
  dio.interceptors.add(
    InterceptorsWrapper(
      onRequest: (options, handler) {
        if (options.path.startsWith('https://127.0.0.1:')) {
          options.path = 'http://${options.path.substring('https://'.length)}';
        }
        handler.next(options);
      },
    ),
  );
  return dio;
}

Future<_Result> _runDownload(
  String url,
  String path, {
  void Function(int, int)? onProgress,
}) async {
  final done = Completer<void>();
  Object? error;
  final manager = DownloadManager(
    url: url,
    path: path,
    onReceiveProgress: onProgress,
    onDone: ([e]) {
      error = e;
      if (!done.isCompleted) done.complete();
    },
    dio: _testDio(),
  );
  await done.future.timeout(const Duration(seconds: 15));
  await manager.task;
  return (status: manager.status, error: error);
}

Future<({HttpServer server, List<String> log})> _startServer(
  Future<void> Function(HttpRequest req, List<String> log) handler,
) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final log = <String>[];
  server.listen((req) async {
    try {
      await handler(req, log);
    } catch (_) {
      try {
        await req.response.close();
      } catch (_) {}
    }
  });
  return (server: server, log: log);
}

String _urlOf(HttpServer server) => 'http://127.0.0.1:${server.port}/video.m4s';

void main() {
  group('parseContentRange', () {
    test('解析 206 的 bytes start-end/total', () {
      final r = DownloadManager.parseContentRange('bytes 100-199/1000')!;
      expect(r.start, 100);
      expect(r.end, 199);
      expect(r.total, 1000);
      expect(r.isRange, isTrue);
      expect(r.isUnsatisfied, isFalse);
    });

    test('解析 416 的 bytes */total', () {
      final r = DownloadManager.parseContentRange('bytes */1234')!;
      expect(r.start, isNull);
      expect(r.end, isNull);
      expect(r.total, 1234);
      expect(r.isRange, isFalse);
      expect(r.isUnsatisfied, isTrue);
    });

    test('total 为 * 时未知', () {
      final r = DownloadManager.parseContentRange('bytes 0-99/*')!;
      expect(r.start, 0);
      expect(r.end, 99);
      expect(r.total, isNull);
    });

    test('大小写/首尾空白容忍，非法格式返回 null', () {
      final r = DownloadManager.parseContentRange(' Bytes 0-1/2 ')!;
      expect(r.start, 0);
      expect(r.end, 1);
      expect(r.total, 2);
      expect(DownloadManager.parseContentRange(null), isNull);
      expect(DownloadManager.parseContentRange(''), isNull);
      expect(DownloadManager.parseContentRange('bytes 0-1'), isNull);
      expect(DownloadManager.parseContentRange('bytes */'), isNull);
      expect(DownloadManager.parseContentRange('bytes 0-1/2/3'), isNull);
      expect(DownloadManager.parseContentRange('items 0-1/2'), isNull);
      expect(DownloadManager.parseContentRange('bytes 0-1/abc'), isNull);
    });
  });

  group('decideResponseAction 续传状态机', () {
    DownloadResponseAction act({
      required int received,
      required int statusCode,
      String? contentRange,
      int? serverLength,
    }) => DownloadManager.decideResponseAction(
      received: received,
      statusCode: statusCode,
      contentRange: contentRange,
      serverLength: serverLength,
    );

    test('received>0 且 206 的 Content-Range 起点等于 received：append', () {
      expect(
        act(received: 100, statusCode: 206, contentRange: 'bytes 100-199/1000'),
        DownloadResponseAction.append,
      );
      // total 为 * 也允许
      expect(
        act(received: 100, statusCode: 206, contentRange: 'bytes 100-199/*'),
        DownloadResponseAction.append,
      );
    });

    test('received>0 且 206 的 Content-Range 起点不匹配：reject', () {
      expect(
        act(received: 100, statusCode: 206, contentRange: 'bytes 0-99/1000'),
        DownloadResponseAction.reject,
      );
      expect(
        act(received: 100, statusCode: 206, contentRange: 'bytes 101-199/1000'),
        DownloadResponseAction.reject,
      );
    });

    test('received>0 且 206 但 Content-Range 缺失/非法/区间越界：reject', () {
      expect(
        act(received: 100, statusCode: 206),
        DownloadResponseAction.reject,
      );
      expect(
        act(received: 100, statusCode: 206, contentRange: 'bytes */1000'),
        DownloadResponseAction.reject,
      );
      expect(
        act(received: 100, statusCode: 206, contentRange: 'bytes 100-99/1000'),
        DownloadResponseAction.reject,
      );
      expect(
        act(
          received: 100,
          statusCode: 206,
          contentRange: 'bytes 100-1000/1000',
        ),
        DownloadResponseAction.reject,
      );
    });

    test('received>0 但服务端返回 200（忽略 Range）：overwrite 截断重下', () {
      expect(
        act(received: 100, statusCode: 200, contentRange: null),
        DownloadResponseAction.overwrite,
      );
    });

    test('received>0 且 416：长度相等判完成，不等/未知则截断重下', () {
      expect(
        act(received: 100, statusCode: 416, contentRange: 'bytes */100'),
        DownloadResponseAction.alreadyComplete,
      );
      expect(
        act(received: 100, statusCode: 416, serverLength: 100),
        DownloadResponseAction.alreadyComplete,
      );
      expect(
        act(received: 100, statusCode: 416, contentRange: 'bytes */200'),
        DownloadResponseAction.restartFromZero,
      );
      expect(
        act(received: 100, statusCode: 416, contentRange: 'bytes */50'),
        DownloadResponseAction.restartFromZero,
      );
      expect(
        act(received: 100, statusCode: 416),
        DownloadResponseAction.restartFromZero,
      );
    });

    test('非 200/206/416（如 403/404/500）一律 reject', () {
      for (final code in [403, 404, 500, 502, 204]) {
        expect(
          act(received: 100, statusCode: code),
          DownloadResponseAction.reject,
        );
        expect(
          act(received: 0, statusCode: code),
          DownloadResponseAction.reject,
        );
      }
    });

    test('received==0：200 从头写入；206 必须 start==0 否则 reject；416 仅总长为 0 算完成', () {
      expect(
        act(received: 0, statusCode: 200),
        DownloadResponseAction.overwrite,
      );
      expect(act(received: 0, statusCode: 206), DownloadResponseAction.reject);
      expect(
        act(received: 0, statusCode: 206, contentRange: 'bytes 0-99/100'),
        DownloadResponseAction.overwrite,
      );
      expect(
        act(received: 0, statusCode: 206, contentRange: 'bytes 5-99/100'),
        DownloadResponseAction.reject,
      );
      expect(
        act(received: 0, statusCode: 206, contentRange: 'bytes 0-99/*'),
        DownloadResponseAction.overwrite,
      );
      expect(
        act(received: 0, statusCode: 416, contentRange: 'bytes */0'),
        DownloadResponseAction.alreadyComplete,
      );
      expect(
        act(received: 0, statusCode: 416, contentRange: 'bytes */10'),
        DownloadResponseAction.reject,
      );
    });

    test('shouldDeleteOnFailure：只有 received==0 允许删除本地文件', () {
      expect(DownloadManager.shouldDeleteOnFailure(0), isTrue);
      expect(DownloadManager.shouldDeleteOnFailure(1), isFalse);
      expect(DownloadManager.shouldDeleteOnFailure(4096), isFalse);
    });
  });

  group('buildRequestHeaders 行为不变', () {
    test('固定 accept-encoding identity，range 放最后不被覆盖，received=0 也带 range', () {
      final input = {'user-agent': 'x', 'range': 'bytes=0-9'};
      final h0 = DownloadManager.buildRequestHeaders(input, 0);
      expect(h0['range'], 'bytes=0-');
      expect(h0['accept-encoding'], 'identity');
      expect(h0['user-agent'], 'x');
      expect(input['range'], 'bytes=0-9');
      final h500 = DownloadManager.buildRequestHeaders(input, 500);
      expect(h500['range'], 'bytes=500-');
      expect(h500['accept-encoding'], 'identity');
      expect(h500['user-agent'], 'x');
      final probe = DownloadManager.buildProbeHeaders({'user-agent': 'x'});
      expect(probe['range'], isNull);
      expect(probe['accept-encoding'], 'identity');
      expect(probe['user-agent'], 'x');
    });
  });

  group('DownloadManager 真实本地 HTTP 服务行为', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('dl_resume_test_');
    });

    tearDown(() async {
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    });

    test('received>0 + 合法 206：追加写入并完成', () async {
      final file = File(p.join(tmp.path, 'video.m4s'));
      await file.writeAsString('AAAA');
      final server = await _startServer((req, log) async {
        log.add('${req.method} ${req.headers.value(HttpHeaders.rangeHeader)}');
        req.response.statusCode = 206;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes 4-9/10',
        );
        req.response.headers.contentLength = 6;
        req.response.add(utf8.encode('BBCCDD'));
        await req.response.close();
      });
      addTearDown(() => server.server.close(force: true));
      final progress = <List<int>>[];
      final res = await _runDownload(
        _urlOf(server.server),
        file.path,
        onProgress: (a, b) => progress.add([a, b]),
      );
      expect(res.status, DownloadStatus.completed);
      expect(res.error, isNull);
      expect(await file.readAsString(), 'AAAABBCCDD');
      expect(server.log, ['GET bytes=4-']);
      expect(progress.last, [10, 10]);
    });

    test('received>0 + 206 Content-Range 起点不匹配：不写入文件并失败', () async {
      final file = File(p.join(tmp.path, 'video.m4s'));
      await file.writeAsString('AAAA');
      final server = await _startServer((req, log) async {
        log.add('${req.method} ${req.headers.value(HttpHeaders.rangeHeader)}');
        req.response.statusCode = 206;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes 0-5/10',
        );
        req.response.headers.contentLength = 6;
        req.response.add(utf8.encode('XXXXXX'));
        await req.response.close();
      });
      addTearDown(() => server.server.close(force: true));
      final res = await _runDownload(_urlOf(server.server), file.path);
      expect(res.status, DownloadStatus.failDownload);
      expect(res.error, isA<DownloadResumeException>());
      expect(await file.readAsString(), 'AAAA');
      expect(server.log.length, 1);
    });

    test('received>0 + 206 缺少 Content-Range：不写入文件并失败', () async {
      final file = File(p.join(tmp.path, 'video.m4s'));
      await file.writeAsString('AAAA');
      final server = await _startServer((req, log) async {
        log.add(req.method);
        req.response.statusCode = 206;
        req.response.headers.contentLength = 6;
        req.response.add(utf8.encode('XXXXXX'));
        await req.response.close();
      });
      addTearDown(() => server.server.close(force: true));
      final res = await _runDownload(_urlOf(server.server), file.path);
      expect(res.status, DownloadStatus.failDownload);
      expect(res.error, isA<DownloadResumeException>());
      expect(await file.readAsString(), 'AAAA');
    });

    test('received>0 但服务端忽略 Range 返回 200：截断旧分片后按完整文件重写', () async {
      final file = File(p.join(tmp.path, 'video.m4s'));
      await file.writeAsString('OLDOLD');
      final server = await _startServer((req, log) async {
        log.add('${req.method} ${req.headers.value(HttpHeaders.rangeHeader)}');
        req.response.statusCode = 200;
        req.response.headers.contentLength = 10;
        req.response.add(utf8.encode('NEWCONTENT'));
        await req.response.close();
      });
      addTearDown(() => server.server.close(force: true));
      final progress = <List<int>>[];
      final res = await _runDownload(
        _urlOf(server.server),
        file.path,
        onProgress: (a, b) => progress.add([a, b]),
      );
      expect(res.status, DownloadStatus.completed);
      expect(res.error, isNull);
      expect(await file.readAsString(), 'NEWCONTENT');
      expect(server.log, ['GET bytes=6-']);
      expect(progress.first, [0, 10]);
      expect(progress.last, [10, 10]);
    });

    test('首次下载 received==0 + 200：正常从头写入', () async {
      final file = File(p.join(tmp.path, 'video.m4s'));
      final server = await _startServer((req, log) async {
        log.add('${req.method} ${req.headers.value(HttpHeaders.rangeHeader)}');
        req.response.statusCode = 200;
        req.response.headers.contentLength = 5;
        req.response.add(utf8.encode('HELLO'));
        await req.response.close();
      });
      addTearDown(() => server.server.close(force: true));
      final progress = <List<int>>[];
      final res = await _runDownload(
        _urlOf(server.server),
        file.path,
        onProgress: (a, b) => progress.add([a, b]),
      );
      expect(res.status, DownloadStatus.completed);
      expect(res.error, isNull);
      expect(await file.readAsString(), 'HELLO');
      expect(server.log, ['GET bytes=0-']);
      expect(progress.first, [0, 5]);
      expect(progress.last, [5, 5]);
    });

    test('received>0 + 416 且本地长度 == 服务端总长度：不写响应体，直接完成', () async {
      final file = File(p.join(tmp.path, 'video.m4s'));
      await file.writeAsString('AAAAAA');
      final server = await _startServer((req, log) async {
        log.add('${req.method} ${req.headers.value(HttpHeaders.rangeHeader)}');
        req.response.statusCode = 416;
        req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */6');
        final body = utf8.encode('error page must not be appended');
        req.response.headers.contentLength = body.length;
        req.response.add(body);
        await req.response.close();
      });
      addTearDown(() => server.server.close(force: true));
      final progress = <List<int>>[];
      final res = await _runDownload(
        _urlOf(server.server),
        file.path,
        onProgress: (a, b) => progress.add([a, b]),
      );
      expect(res.status, DownloadStatus.completed);
      expect(res.error, isNull);
      expect(await file.readAsString(), 'AAAAAA');
      expect(server.log, ['GET bytes=6-']);
      expect(progress.last, [6, 6]);
    });

    test('received>0 + 416 且长度不等：截断本地文件并从 0 重新下载完整文件', () async {
      final file = File(p.join(tmp.path, 'video.m4s'));
      await file.writeAsString('AAAA');
      final server = await _startServer((req, log) async {
        final range = req.headers.value(HttpHeaders.rangeHeader);
        log.add('${req.method} $range');
        if (range == 'bytes=4-') {
          req.response.statusCode = 416;
          req.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes */10',
          );
          final body = utf8.encode('range error');
          req.response.headers.contentLength = body.length;
          req.response.add(body);
        } else {
          req.response.statusCode = 200;
          req.response.headers.contentLength = 10;
          req.response.add(utf8.encode('0123456789'));
        }
        await req.response.close();
      });
      addTearDown(() => server.server.close(force: true));
      final res = await _runDownload(_urlOf(server.server), file.path);
      expect(res.status, DownloadStatus.completed);
      expect(res.error, isNull);
      expect(await file.readAsString(), '0123456789');
      expect(server.log, ['GET bytes=4-', 'GET bytes=0-']);
    });

    test('received>0 + 416 无 Content-Range：HEAD 探测总长度，相等同样直接完成', () async {
      final file = File(p.join(tmp.path, 'video.m4s'));
      await file.writeAsString('AAAA');
      final server = await _startServer((req, log) async {
        log.add(req.method);
        if (req.method == 'HEAD') {
          req.response.statusCode = 200;
          req.response.headers.contentLength = 4;
          await req.response.close();
          return;
        }
        req.response.statusCode = 416;
        req.response.headers.contentLength = 0;
        await req.response.close();
      });
      addTearDown(() => server.server.close(force: true));
      final res = await _runDownload(_urlOf(server.server), file.path);
      expect(res.status, DownloadStatus.completed);
      expect(res.error, isNull);
      expect(await file.readAsString(), 'AAAA');
      expect(server.log, ['GET', 'HEAD']);
    });

    test('DioException（403/500/503）时 received>0 保留已下载前缀', () async {
      for (final code in [403, 500, 503]) {
        final file = File(p.join(tmp.path, 'video_$code.m4s'));
        await file.writeAsString('AAAA');
        final server = await _startServer((req, log) async {
          log.add(
            '${req.method} ${req.headers.value(HttpHeaders.rangeHeader)}',
          );
          req.response.statusCode = code;
          final body = utf8.encode('error $code');
          req.response.headers.contentLength = body.length;
          req.response.add(body);
          await req.response.close();
        });
        try {
          final res = await _runDownload(_urlOf(server.server), file.path);
          expect(res.status, DownloadStatus.failDownload, reason: 'code=$code');
          expect(res.error, isA<DioException>(), reason: 'code=$code');
          expect(file.existsSync(), isTrue, reason: 'code=$code');
          expect(await file.readAsString(), 'AAAA', reason: 'code=$code');
          expect(server.log, ['GET bytes=4-'], reason: 'code=$code');
        } finally {
          await server.server.close(force: true);
        }
      }
    });

    test('DioException 且本地为空（received==0）：清理空文件', () async {
      final file = File(p.join(tmp.path, 'video.m4s'));
      final server = await _startServer((req, log) async {
        req.response.statusCode = 403;
        final body = utf8.encode('forbidden');
        req.response.headers.contentLength = body.length;
        req.response.add(body);
        await req.response.close();
      });
      addTearDown(() => server.server.close(force: true));
      final res = await _runDownload(_urlOf(server.server), file.path);
      expect(res.status, DownloadStatus.failDownload);
      expect(res.error, isA<DioException>());
      expect(file.existsSync(), isFalse);
    });

    test('received==0 时 206 起点非 0：拒绝写入且不产生脏文件', () async {
      final file = File(p.join(tmp.path, 'video.m4s'));
      final server = await _startServer((req, log) async {
        req.response.statusCode = 206;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes 10-19/100',
        );
        req.response.headers.contentLength = 10;
        req.response.add(utf8.encode('0123456789'));
        await req.response.close();
      });
      addTearDown(() => server.server.close(force: true));
      final res = await _runDownload(_urlOf(server.server), file.path);
      expect(res.status, DownloadStatus.failDownload);
      expect(res.error, isA<DownloadResumeException>());
      expect(file.existsSync(), isFalse);
    });

    test('206 end < total-1 分段响应：自动续拉剩余字节直到完整完成', () async {
      final file = File(p.join(tmp.path, 'video.m4s'));
      final server = await _startServer((req, log) async {
        final range = req.headers.value(HttpHeaders.rangeHeader) ?? '';
        log.add(range);
        final start = int.parse(range.substring(6).split('-').first);
        // 每次最多给 5 字节分段，模拟分段返回
        final end = (start + 4) < 9 ? (start + 4) : 9;
        final bytes = utf8.encode('0123456789').sublist(start, end + 1);
        req.response.statusCode = 206;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/10',
        );
        req.response.headers.contentLength = bytes.length;
        req.response.add(bytes);
        await req.response.close();
      });
      addTearDown(() => server.server.close(force: true));
      final progress = <List<int>>[];
      final res = await _runDownload(
        _urlOf(server.server),
        file.path,
        onProgress: (p, t) => progress.add([p, t]),
      );
      expect(res.status, DownloadStatus.completed, reason: '${res.error}');
      expect(await file.readAsString(), '0123456789');
      expect(server.log, ['bytes=0-', 'bytes=5-']);
      // 首轮分段长度只有 5，但 progress 回调的 total 必须是完整服务端大小 10
      expect(progress.first, [0, 10]);
      expect(
        progress.every((e) => e[1] == 10),
        isTrue,
        reason: 'all progress totals must be serverTotal',
      );
      expect(progress.last[0], 10);
      // 模拟 DownloadService._onReceive 记录 totalBytes / downloadedBytes 并核对完成回调
      var totalBytes = 0;
      var downloadedBytes = 0;
      for (final [p, t] in progress) {
        if (t != 0 && (p == 0 || t > totalBytes)) totalBytes = t;
        downloadedBytes = p;
      }
      downloadedBytes = totalBytes; // _onDone 同步 downloadedBytes = totalBytes
      expect(totalBytes, 10);
      expect(downloadedBytes, 10);
    });

    test('206 响应体被截短（written < end+1）时失败并保留已写有效前缀供续传', () async {
      final file = File(p.join(tmp.path, 'video.m4s'));
      var first = true;
      final server = await _startServer((req, log) async {
        req.response.statusCode = 206;
        if (first) {
          first = false;
          // 声明 0-9/10 却只写 4 字节后强关，HttpClient 流会抛错或结束，均不得标记 completed
          req.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes 0-9/10',
          );
          req.response.headers.contentLength = 4;
          req.response.add(utf8.encode('0123'));
          await req.response.close();
        } else {
          req.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes 4-9/10',
          );
          req.response.headers.contentLength = 6;
          req.response.add(utf8.encode('456789'));
          await req.response.close();
        }
      });
      addTearDown(() => server.server.close(force: true));
      final res1 = await _runDownload(_urlOf(server.server), file.path);
      expect(res1.status, DownloadStatus.failDownload);
      expect(file.existsSync(), isTrue);
      final partialLen = await file.length();
      expect(partialLen, 4);
      // 下一次重新下载从 4 续传成功拿到完整内容
      final res2 = await _runDownload(_urlOf(server.server), file.path);
      expect(res2.status, DownloadStatus.completed, reason: '${res2.error}');
      expect(await file.readAsString(), '0123456789');
    });
  });
}
