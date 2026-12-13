import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:iris/features/play/player_page.dart';
import 'package:iris/features/play/stream_proxy_io.dart';

Uint8List _makePayload(int length) {
  final data = Uint8List(length);
  for (var i = 0; i < length; i++) {
    data[i] = (i * 31 + 17) & 0xFF;
  }
  return data;
}

Future<({int statusCode, HttpHeaders headers, Uint8List body})> _httpGet(
  HttpClient client,
  String url, {
  String? range,
  String method = 'GET',
}) async {
  final req = method == 'HEAD'
      ? await client.headUrl(Uri.parse(url))
      : await client.getUrl(Uri.parse(url));
  if (range != null) {
    req.headers.set(HttpHeaders.rangeHeader, range);
  }
  final resp = await req.close();
  final builder = BytesBuilder(copy: false);
  await for (final chunk in resp) {
    builder.add(chunk);
  }
  return (
    statusCode: resp.statusCode,
    headers: resp.headers,
    body: builder.takeBytes(),
  );
}

void main() {
  group('parseByteRange', () {
    test('无 Range 头时返回全量区间', () {
      final parsed = parseByteRange(null, 1000);
      expect(parsed, (start: 0, end: 999, isPartial: false));
    });

    test('解析开区间、闭区间和后缀区间', () {
      expect(parseByteRange('bytes=100-', 1000), (
        start: 100,
        end: 999,
        isPartial: true,
      ));
      expect(parseByteRange('bytes=100-199', 1000), (
        start: 100,
        end: 199,
        isPartial: true,
      ));
      expect(parseByteRange('bytes=900-2000', 1000), (
        start: 900,
        end: 999,
        isPartial: true,
      ));
      expect(parseByteRange('bytes=-50', 1000), (
        start: 950,
        end: 999,
        isPartial: true,
      ));
    });

    test('越界或非法 Range 返回 null', () {
      expect(parseByteRange('bytes=1000-', 1000), isNull);
      expect(parseByteRange('bytes=500-400', 1000), isNull);
      expect(parseByteRange('items=0-10', 1000), isNull);
      expect(parseByteRange('bytes=-0', 1000), isNull);
    });
  });

  group('parseContentRangeTotal', () {
    test('提取 206 响应总字节数', () {
      expect(parseContentRangeTotal('bytes 0-0/32212254720'), 32212254720);
      expect(parseContentRangeTotal('bytes 0-0/*'), isNull);
      expect(parseContentRangeTotal(null), isNull);
    });
  });

  group('formatTransferSpeed', () {
    test('按 B/s、KB/s、MB/s 格式化速度', () {
      expect(formatTransferSpeed(0), '--');
      expect(formatTransferSpeed(512), '512 B/s');
      expect(formatTransferSpeed(512 * 1024), '512 KB/s');
      expect(formatTransferSpeed(24.6 * 1024 * 1024), '24.6 MB/s');
    });
  });

  group('LocalStreamProxy', () {
    late HttpClient client;

    setUp(() {
      client = HttpClient();
    });

    tearDown(() {
      client.close(force: true);
    });

    test('并发预取不超过最大连接上限，且输出字节与源完全一致', () async {
      // 192 KiB 文件，每块 32 KiB（共 6 块），并发上限 3
      final payload = _makePayload(192 * 1024);
      var inFlight = 0;
      var maxInFlight = 0;
      var rangeRequests = 0;

      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      upstream.listen((req) async {
        final range = req.headers.value(HttpHeaders.rangeHeader);
        final parsed = parseByteRange(range, payload.length);
        if (parsed == null) {
          req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          await req.response.close();
          return;
        }
        final isProbe = parsed.start == 0 && parsed.end == 0;
        if (!isProbe) {
          rangeRequests++;
          inFlight++;
          if (inFlight > maxInFlight) maxInFlight = inFlight;
          // 模拟网盘单连接耗时，确保并发槽位被同时占用
          await Future<void>.delayed(const Duration(milliseconds: 45));
        }
        try {
          req.response.statusCode = parsed.isPartial
              ? HttpStatus.partialContent
              : HttpStatus.ok;
          req.response.headers
            ..set(HttpHeaders.acceptRangesHeader, 'bytes')
            ..set(HttpHeaders.contentTypeHeader, 'video/x-matroska')
            ..set(
              HttpHeaders.contentLengthHeader,
              '${parsed.end - parsed.start + 1}',
            );
          if (parsed.isPartial) {
            req.response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes ${parsed.start}-${parsed.end}/${payload.length}',
            );
          }
          req.response.add(payload.sublist(parsed.start, parsed.end + 1));
          await req.response.close();
        } finally {
          if (!isProbe) inFlight--;
        }
      });

      final proxy = LocalStreamProxy(
        maxConcurrency: 3,
        chunkSize: 32 * 1024,
        prefetchChunks: 4,
        maxCachedChunks: 6,
        minProxySize: 64 * 1024,
        userAgent: 'libmpv',
      );

      try {
        final sourceUrl = 'http://127.0.0.1:${upstream.port}/movie.mkv';
        final localUrl = await proxy.prepare(sourceUrl);
        expect(proxy.active, isTrue);
        expect(localUrl, startsWith('http://127.0.0.1:'));
        expect(localUrl, endsWith('/movie.mkv'));

        // HEAD 返回完整文件长度
        final head = await _httpGet(client, localUrl, method: 'HEAD');
        expect(head.statusCode, HttpStatus.ok);
        expect(
          head.headers.value(HttpHeaders.contentLengthHeader),
          '${payload.length}',
        );
        expect(head.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');

        // 顺序读取全文件，触发 3 路并发预取
        final full = await _httpGet(client, localUrl, range: 'bytes=0-');
        expect(full.statusCode, HttpStatus.partialContent);
        expect(full.body, payload);
        expect(rangeRequests, greaterThanOrEqualTo(6));
        expect(maxInFlight, greaterThanOrEqualTo(2));
        expect(maxInFlight, lessThanOrEqualTo(3));
        expect(proxy.bytesPerSecond, greaterThan(0));

        // 随机 Range seek（跨块区间）与越界 416
        final mid = await _httpGet(
          client,
          localUrl,
          range: 'bytes=50000-110000',
        );
        expect(mid.statusCode, HttpStatus.partialContent);
        expect(
          mid.headers.value(HttpHeaders.contentRangeHeader),
          'bytes 50000-110000/${payload.length}',
        );
        expect(mid.body, payload.sublist(50000, 110001));

        final invalid = await _httpGet(
          client,
          localUrl,
          range: 'bytes=9999999-',
        );
        expect(invalid.statusCode, HttpStatus.requestedRangeNotSatisfiable);
      } finally {
        await proxy.close();
        await upstream.close(force: true);
      }
    });

    test('上游不支持 Range 时透明回退直链', () async {
      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      upstream.listen((req) async {
        req.response.statusCode = HttpStatus.ok;
        req.response.write('no range support');
        await req.response.close();
      });

      final proxy = LocalStreamProxy(
        chunkSize: 32 * 1024,
        minProxySize: 16 * 1024,
      );
      try {
        final url = 'http://127.0.0.1:${upstream.port}/stream.mkv';
        final result = await proxy.prepare(url);
        expect(result, url);
        expect(proxy.active, isFalse);
      } finally {
        await proxy.close();
        await upstream.close(force: true);
      }
    });

    test('直链中途过期返回 403 时自动重解析并续传成功', () async {
      final payload = _makePayload(96 * 1024);
      var refreshed = false;

      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      upstream.listen((req) async {
        final path = req.uri.path;
        final parsed = parseByteRange(
          req.headers.value(HttpHeaders.rangeHeader),
          payload.length,
        )!;
        final isProbe = parsed.start == 0 && parsed.end == 0;

        // 旧直链仅让 probe 和第一块通过，第二块起模拟 403 过期
        if (path == '/old.mkv' && !isProbe && parsed.start >= 32 * 1024) {
          req.response.statusCode = HttpStatus.forbidden;
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers
          ..set(HttpHeaders.acceptRangesHeader, 'bytes')
          ..set(
            HttpHeaders.contentRangeHeader,
            'bytes ${parsed.start}-${parsed.end}/${payload.length}',
          )
          ..set(
            HttpHeaders.contentLengthHeader,
            '${parsed.end - parsed.start + 1}',
          );
        req.response.add(payload.sublist(parsed.start, parsed.end + 1));
        await req.response.close();
      });

      final oldUrl = 'http://127.0.0.1:${upstream.port}/old.mkv';
      final newUrl = 'http://127.0.0.1:${upstream.port}/new.mkv';

      final proxy = LocalStreamProxy(
        maxConcurrency: 2,
        chunkSize: 32 * 1024,
        prefetchChunks: 2,
        maxCachedChunks: 4,
        minProxySize: 32 * 1024,
        retryBackoff: const Duration(milliseconds: 20),
        refreshCooldown: Duration.zero,
        resolveDirectUrl: (_) async {
          refreshed = true;
          return newUrl;
        },
      );

      try {
        final localUrl = await proxy.prepare(
          'http://127.0.0.1:${upstream.port}/play/tok/movie.mkv',
          resolvedUrl: oldUrl,
        );
        expect(proxy.active, isTrue);

        final res = await _httpGet(client, localUrl, range: 'bytes=0-');
        expect(res.statusCode, HttpStatus.partialContent);
        expect(res.body, payload);
        expect(refreshed, isTrue);
      } finally {
        await proxy.close();
        await upstream.close(force: true);
      }
    });

    test('分片之间复用 Keep-Alive 连接，不会每块新建 TCP 连接', () async {
      // 256 KiB 文件，每块 32 KiB（共 8 块），并发上限 3
      final payload = _makePayload(256 * 1024);
      final remotePorts = <int>{};

      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      upstream.listen((req) async {
        final port = req.connectionInfo?.remotePort;
        if (port != null) remotePorts.add(port);
        final parsed = parseByteRange(
          req.headers.value(HttpHeaders.rangeHeader),
          payload.length,
        )!;
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers
          ..set(HttpHeaders.acceptRangesHeader, 'bytes')
          ..set(
            HttpHeaders.contentRangeHeader,
            'bytes ${parsed.start}-${parsed.end}/${payload.length}',
          )
          ..set(
            HttpHeaders.contentLengthHeader,
            '${parsed.end - parsed.start + 1}',
          );
        req.response.add(payload.sublist(parsed.start, parsed.end + 1));
        await req.response.close();
      });

      final proxy = LocalStreamProxy(
        maxConcurrency: 3,
        chunkSize: 32 * 1024,
        prefetchChunks: 4,
        maxCachedChunks: 6,
        minProxySize: 64 * 1024,
      );

      try {
        final localUrl = await proxy.prepare(
          'http://127.0.0.1:${upstream.port}/keepalive.mkv',
        );
        final res = await _httpGet(client, localUrl, range: 'bytes=0-');
        expect(res.statusCode, HttpStatus.partialContent);
        expect(res.body, payload);
        // 8 个分片 + 1 次探测，全部复用 <= 3 条 Keep-Alive TCP 连接
        expect(remotePorts.length, lessThanOrEqualTo(3));
      } finally {
        await proxy.close();
        await upstream.close(force: true);
      }
    });

    test('上游并发超过 2 路返回 403 时自动降档并无感续传', () async {
      final payload = _makePayload(192 * 1024);
      var inFlight = 0;

      final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      upstream.listen((req) async {
        final parsed = parseByteRange(
          req.headers.value(HttpHeaders.rangeHeader),
          payload.length,
        )!;
        final isProbe = parsed.start == 0 && parsed.end == 0;
        if (!isProbe) {
          inFlight++;
          if (inFlight > 2) {
            inFlight--;
            req.response.statusCode = HttpStatus.forbidden;
            await req.response.close();
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 35));
        }
        try {
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers
            ..set(HttpHeaders.acceptRangesHeader, 'bytes')
            ..set(
              HttpHeaders.contentRangeHeader,
              'bytes ${parsed.start}-${parsed.end}/${payload.length}',
            )
            ..set(
              HttpHeaders.contentLengthHeader,
              '${parsed.end - parsed.start + 1}',
            );
          req.response.add(payload.sublist(parsed.start, parsed.end + 1));
          await req.response.close();
        } finally {
          if (!isProbe) inFlight--;
        }
      });

      final proxy = LocalStreamProxy(
        maxConcurrency: 3,
        chunkSize: 32 * 1024,
        prefetchChunks: 4,
        maxCachedChunks: 6,
        minProxySize: 64 * 1024,
        retryBackoff: const Duration(milliseconds: 25),
      );

      try {
        final localUrl = await proxy.prepare(
          'http://127.0.0.1:${upstream.port}/capped.mkv',
        );
        final res = await _httpGet(client, localUrl, range: 'bytes=0-');
        expect(res.statusCode, HttpStatus.partialContent);
        expect(res.body, payload);
        expect(proxy.effectiveConcurrency, lessThanOrEqualTo(2));
      } finally {
        await proxy.close();
        await upstream.close(force: true);
      }
    });
  });
}
