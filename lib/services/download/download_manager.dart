import 'dart:async';
import 'dart:io';

import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/models_new/download/bili_download_entry_info.dart';
import 'package:PiliPlus/utils/extension/file_ext.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/extension/string_ext.dart';
import 'package:dio/dio.dart';

/// 续传响应判定结果（纯逻辑，便于单测）。
enum DownloadResponseAction {
  /// 从 0 覆盖写入：首次下载，或续传时服务端忽略 Range 返回 200（先截断本地文件）。
  overwrite,

  /// 校验通过的 206：在已有前缀后追加写入。
  append,

  /// 416 且本地文件长度 == 服务端总长度：本地文件已完整，直接走完成回调。
  alreadyComplete,

  /// 416 且本地长度与服务端总长度不符（或总长度未知）：清空本地文件从 0 重新下载。
  restartFromZero,

  /// 响应不符合续传约定（Content-Range 缺失/起点不匹配、非预期状态码等）：
  /// 不写入文件，按失败处理。
  reject,
}

/// Content-Range 响应头解析结果。
class ContentRangeInfo {
  /// 起始字节；`bytes */total`（416）时为 null。
  final int? start;

  /// 结束字节（含）；`bytes */total` 时为 null。
  final int? end;

  /// 资源总长度；`*` 未知时为 null。
  final int? total;

  const ContentRangeInfo({this.start, this.end, this.total});

  bool get isRange => start != null && end != null;
  bool get isUnsatisfied => start == null;
}

/// 续传响应不满足约定（如 Content-Range 起点与本地已下载长度不一致）。
class DownloadResumeException implements Exception {
  final String message;

  const DownloadResumeException(this.message);

  @override
  String toString() => 'DownloadResumeException: $message';
}

class DownloadManager {
  final String url;
  final String path;
  final void Function(int, int)? onReceiveProgress;
  final void Function([Object? error]) onDone;
  final Map<String, String> headers;
  final Dio? _dioOverride;

  DownloadStatus _status = DownloadStatus.downloading;

  DownloadStatus get status => _status;
  final _cancelToken = CancelToken();
  late Future<void> task;

  DownloadManager({
    required this.url,
    required this.path,
    required this.onReceiveProgress,
    required this.onDone,
    this.headers = const {},
    Dio? dio,
  }) : _dioOverride = dio {
    task = _start();
  }

  /// 默认走全局 http11Dio；测试可注入指向本地 HttpServer 的 Dio。
  Dio get _dio => _dioOverride ?? Request.http11Dio;

  static Map<String, String> buildRequestHeaders(
    Map<String, String> headers,
    int received,
  ) => {'accept-encoding': 'identity', ...headers, 'range': 'bytes=$received-'};

  /// HEAD 探测服务端总长度时用的请求头：与普通下载一致，但不带 Range。
  static Map<String, String> buildProbeHeaders(Map<String, String> headers) => {
    'accept-encoding': 'identity',
    ...headers,
  };

  static final RegExp _contentRangeRegExp = RegExp(
    r'^bytes\s+(?:(\d+)-(\d+)|\*)/(\d+|\*)$',
  );

  /// 解析 `Content-Range: bytes start-end/total` 或 `bytes */total`（416）。
  static ContentRangeInfo? parseContentRange(String? raw) {
    if (raw == null) return null;
    final match = _contentRangeRegExp.firstMatch(raw.trim().toLowerCase());
    if (match == null) return null;
    final start = match.group(1);
    final end = match.group(2);
    final total = match.group(3);
    final parsedTotal = total == null || total == '*'
        ? null
        : int.tryParse(total);
    if (total != null && total != '*' && parsedTotal == null) return null;
    return ContentRangeInfo(
      start: start == null ? null : int.tryParse(start),
      end: end == null ? null : int.tryParse(end),
      total: parsedTotal,
    );
  }

  /// 根据本地已收到的字节数 [received]、响应状态码与 Content-Range 决定如何处理响应。
  /// [serverLength] 为 416 时通过 HEAD 或其它途径拿到的服务端总长度（没有则传 null）。
  static DownloadResponseAction decideResponseAction({
    required int received,
    required int statusCode,
    String? contentRange,
    int? serverLength,
  }) {
    final parsed = parseContentRange(contentRange);
    final serverTotal = parsed?.total ?? serverLength;

    // 所有 206 统一要求 Content-Range 的 start == received（含 received==0 时 start 必须为 0）。
    if (statusCode == 206) {
      if (parsed == null || !parsed.isRange) {
        return DownloadResponseAction.reject;
      }
      if (received < 0 || parsed.start != received) {
        return DownloadResponseAction.reject;
      }
      if (parsed.end! < parsed.start!) {
        return DownloadResponseAction.reject;
      }
      if (parsed.total != null && parsed.end! >= parsed.total!) {
        return DownloadResponseAction.reject;
      }
      return received == 0
          ? DownloadResponseAction.overwrite
          : DownloadResponseAction.append;
    }

    if (received <= 0) {
      if (statusCode == 200) {
        return DownloadResponseAction.overwrite;
      }
      if (statusCode == 416 && serverTotal == 0) {
        return DownloadResponseAction.alreadyComplete;
      }
      return DownloadResponseAction.reject;
    }

    if (statusCode == 200) {
      // 服务端忽略了 Range：截断本地文件后从头接收这一份完整响应。
      return DownloadResponseAction.overwrite;
    }

    if (statusCode == 416) {
      if (serverTotal == null) {
        return DownloadResponseAction.restartFromZero;
      }
      if (serverTotal == received) {
        return DownloadResponseAction.alreadyComplete;
      }
      return DownloadResponseAction.restartFromZero;
    }

    return DownloadResponseAction.reject;
  }

  /// 请求阶段失败时是否清理本地文件：只有本地没有有效前缀（received == 0）才允许删除。
  static bool shouldDeleteOnFailure(int received) => received <= 0;

  Future<void> _start() async {
    final file = File(path);
    if (!file.existsSync()) {
      file.createSync(recursive: true);
    }

    Future<void> fail(Object error, {required bool delete}) async {
      if (_status == DownloadStatus.downloading) {
        _status = DownloadStatus.failDownload;
        if (delete && file.existsSync()) {
          await file.tryDel();
        }
      }
      onDone(error);
    }

    // 416 且本地长度与服务端总长度不符时，最多截断重下一次，避免死循环。
    var restarted = false;
    var partialRangeRounds = 0;
    while (true) {
      final received = await file.length();

      Response<ResponseBody> response;
      try {
        response = await _dio.get<ResponseBody>(
          url.http2https,
          options: Options(
            // range 放最后确保不被外部 headers 覆盖；NoAccount 避免 AccountManager
            // 注入默认 Referer（??= HttpString.baseUrl）导致解锁流 403 或携带 Cookie。
            headers: buildRequestHeaders(headers, received),
            extra: {'account': const NoAccount()},
            responseType: ResponseType.stream,
            validateStatus: (status) =>
                status != null &&
                (status == 416 || (status >= 200 && status < 300)),
          ),
          cancelToken: _cancelToken,
        );
      } on DioException catch (e) {
        // 403/5xx/网络抖动：已下载的有效前缀必须保留（getVideoUrl 下次会换新 URL/token
        // 续传）；只有本地原本为空（received == 0，本次没写出任何有效数据）才清理。
        await fail(e, delete: shouldDeleteOnFailure(received));
        return;
      }

      final data = response.data!;
      final statusCode = response.statusCode ?? 0;
      final contentRange = response.headers.value('content-range');

      if (statusCode == 416) {
        // 416 的响应体是错误页，绝不能写入文件。
        await _discardBody(data);
        var serverTotal = parseContentRange(contentRange)?.total;
        serverTotal ??= await _probeServerLength();
        final action = decideResponseAction(
          received: received,
          statusCode: statusCode,
          contentRange: contentRange,
          serverLength: serverTotal,
        );
        if (action == DownloadResponseAction.alreadyComplete) {
          onReceiveProgress?.call(0, received);
          onReceiveProgress?.call(received, received);
          _status = DownloadStatus.completed;
          onDone();
          return;
        }
        if (action == DownloadResponseAction.restartFromZero && !restarted) {
          restarted = true;
          await file.writeAsBytes(const [], flush: true);
          continue;
        }
        await fail(
          DownloadResumeException(
            'HTTP 416: local=$received server=${serverTotal ?? 'unknown'}',
          ),
          delete: shouldDeleteOnFailure(received),
        );
        return;
      }

      final action = decideResponseAction(
        received: received,
        statusCode: statusCode,
        contentRange: contentRange,
      );
      if (action != DownloadResponseAction.overwrite &&
          action != DownloadResponseAction.append) {
        // 不满足续传校验（如 Content-Range 起点不匹配 / 非 200/206）：
        // 在写入文件前拦截，绝不把错误响应写进本地分片。
        await _discardBody(data);
        await fail(
          DownloadResumeException(
            'unexpected response: status=$statusCode '
            'content-range=$contentRange local=$received',
          ),
          delete: shouldDeleteOnFailure(received),
        );
        return;
      }

      final append = action == DownloadResponseAction.append;
      final startOffset = append ? received : 0;
      final IOSink sink = file.openWrite(
        mode: append ? FileMode.writeOnlyAppend : FileMode.writeOnly,
      );
      // data.contentLength == -1 表示长度未知，与原实现保持一致直接相加。
      // 206 分段时 contentLength 只是本段长度，进度总数必须用服务端完整大小 serverTotal。
      final parsedRange = parseContentRange(contentRange);
      final serverTotal = parsedRange?.total;
      final totalBytes = serverTotal ?? (data.contentLength + startOffset);
      if (startOffset == 0) {
        onReceiveProgress?.call(0, totalBytes);
      }

      var written = startOffset;
      final expectedEnd = statusCode == 206 ? parsedRange?.end : null;
      int? last;
      try {
        await for (final chunk in data.stream) {
          sink.add(chunk);
          written += chunk.length;
          final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          if (last != now) {
            last = now;
            onReceiveProgress?.call(written, totalBytes);
          }
        }
        await sink.close();
        if (expectedEnd != null) {
          final expectedWritten = expectedEnd + 1;
          if (written != expectedWritten) {
            // 实际字节与 Content-Range 声明不符：少字节保留有效前缀供下次续传，多字节清空避免错位
            await fail(
              DownloadResumeException(
                'body bytes mismatch Content-Range: wrote=$written expected=$expectedWritten',
              ),
              delete:
                  written > expectedWritten || shouldDeleteOnFailure(written),
            );
            return;
          }
          if (serverTotal != null && expectedEnd < serverTotal - 1) {
            // 服务端只给到非末尾分段（end < total-1）：文件已有完整前缀 end+1，继续下一轮拉剩余
            if (partialRangeRounds++ >= 64) {
              await fail(
                const DownloadResumeException('too many partial 206 segments'),
                delete: false,
              );
              return;
            }
            onReceiveProgress?.call(written, totalBytes);
            continue;
          }
        }
        _status = DownloadStatus.completed;
        onDone();
        return;
      } catch (e) {
        try {
          await sink.close();
        } catch (_) {}
        // 已经写入的字节都来自通过校验的响应流，保留作为下次续传的前缀。
        await fail(e, delete: false);
        return;
      }
    }
  }

  /// 取消订阅即释放连接，不读取（可能很大的）被拒绝的响应体。
  static Future<void> _discardBody(ResponseBody body) async {
    try {
      await body.stream.listen(null).cancel();
    } catch (_) {}
  }

  /// 416 响应未带 `Content-Range: bytes */total` 时，用 HEAD 的 Content-Length 探测服务端总长度。
  Future<int?> _probeServerLength() async {
    try {
      final res = await _dio.head<void>(
        url.http2https,
        options: Options(
          headers: buildProbeHeaders(headers),
          extra: {'account': const NoAccount()},
          validateStatus: (status) =>
              status != null && status >= 200 && status < 400,
        ),
        cancelToken: _cancelToken,
      );
      final raw = res.headers.value(Headers.contentLengthHeader);
      if (raw == null) return null;
      return int.tryParse(raw);
    } catch (_) {
      return null;
    }
  }

  Future<void> cancel({required bool isDelete}) {
    if (!isDelete && _status == DownloadStatus.downloading) {
      _status = DownloadStatus.pause;
    }
    if (!_cancelToken.isCancelled) {
      _cancelToken.cancel();
    }
    return task;
  }
}
