import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// 预解析 302 跳转并返回直链的回调（失败时可返回原地址或 null）。
typedef DirectUrlResolver = Future<String?> Function(String sourceUrl);

/// 解析 HTTP `Range` 请求头。
///
/// 返回 `(start, end, isPartial)`；请求头非法或越界时返回 `null`（应回 416）。
({int start, int end, bool isPartial})? parseByteRange(
  String? header,
  int totalSize,
) {
  if (totalSize <= 0) return null;
  if (header == null || header.trim().isEmpty) {
    return (start: 0, end: totalSize - 1, isPartial: false);
  }
  final trimmed = header.trim();
  if (!trimmed.toLowerCase().startsWith('bytes=')) return null;
  final spec = trimmed.substring(6).split(',').first.trim();
  final dash = spec.indexOf('-');
  if (dash < 0) return null;
  final startPart = spec.substring(0, dash).trim();
  final endPart = spec.substring(dash + 1).trim();

  if (startPart.isEmpty) {
    final suffix = int.tryParse(endPart);
    if (suffix == null || suffix <= 0) return null;
    final start = math.max(0, totalSize - suffix);
    return (start: start, end: totalSize - 1, isPartial: true);
  }

  final start = int.tryParse(startPart);
  if (start == null || start < 0 || start >= totalSize) return null;
  if (endPart.isEmpty) {
    return (start: start, end: totalSize - 1, isPartial: true);
  }
  final rawEnd = int.tryParse(endPart);
  if (rawEnd == null || rawEnd < start) return null;
  final end = math.min(rawEnd, totalSize - 1);
  return (start: start, end: end, isPartial: true);
}

/// 从 `206 Partial Content` 的 `Content-Range` 头提取总字节数。
int? parseContentRangeTotal(String? header) {
  if (header == null) return null;
  final match = RegExp(
    r'^bytes\s+\d+-\d+/(\d+)$',
    caseSensitive: false,
  ).firstMatch(header.trim());
  if (match == null) return null;
  return int.tryParse(match.group(1)!);
}

/// 本地多线程 Range 预取代理：
///
/// libmpv / FFmpeg 的 HTTP 层严格使用单 TCP 连接顺序拉流；在 115 等单连接限速约
/// 7–10 MB/s 的网盘 CDN 上，播放 30 GB 级高码率 4K 片源时峰值码率会打穿单连接上限。
/// 本代理在 `127.0.0.1` 起一个本地 HTTP 服务，将大文件切块并以最多 [maxConcurrency]
/// 条并发 Range 连接预取到有界滑动窗口内存缓存中：
/// - 首块边下边吐（不等待整块落盘/下完），不增加起播和 seek 延迟；
/// - 严格限制全局并发连接数（默认 3，贴合 115 同一直链最多 3 并发的硬上限，避免 403）；
/// - seek 跳出窗口时立即取消旧窗口的在途分片，释放连接槽位；
/// - 上游直链中途过期返回 401/403/410 时自动回调 [resolveDirectUrl] 刷新直链并重试；
/// - 上游不支持 Range 或文件过小时透明回退直链，不影响播放。
class LocalStreamProxy {
  LocalStreamProxy({
    this.maxConcurrency = 3,
    this.chunkSize = 4 * 1024 * 1024,
    this.prefetchChunks = 5,
    this.maxCachedChunks = 12,
    this.minProxySize = 2 * 1024 * 1024,
    this.userAgent = 'libmpv',
    this.resolveDirectUrl,
    this.retryBackoff = const Duration(milliseconds: 200),
    this.refreshCooldown = const Duration(seconds: 5),
  }) : assert(maxConcurrency >= 1),
       assert(chunkSize >= 16 * 1024),
       assert(maxCachedChunks >= 2);

  final int maxConcurrency;
  final int chunkSize;
  final int prefetchChunks;
  final int maxCachedChunks;
  final int minProxySize;
  final String userAgent;
  final DirectUrlResolver? resolveDirectUrl;
  final Duration retryBackoff;
  final Duration refreshCooldown;

  HttpServer? _server;
  HttpClient? _client;
  _ProxySession? _session;
  int _nextSessionId = 0;
  bool _closed = false;

  /// 最近 2 秒窗口内的上游实时下载速度（字节/秒）。
  double get bytesPerSecond => _session?.speedMeter.bytesPerSecond ?? 0;

  /// 当前是否正通过本地并发代理提供媒体流。
  bool get active => _session != null && !_closed;

  /// 当前生效的最大上游并发数（遇到 403/429 时会自动降档）。
  int get effectiveConcurrency => _session?.effectiveConcurrency ?? 0;

  /// 探测上游是否支持 Range 并发拉流；支持时返回 `http://127.0.0.1:<port>/...`，
  /// 否则返回已解析的直链（或原地址）作为透明回退。
  Future<String> prepare(String sourceUrl, {String? resolvedUrl}) async {
    if (_closed) return resolvedUrl ?? sourceUrl;
    await reset();

    final initialUrl =
        resolvedUrl ?? await _safeResolve(sourceUrl) ?? sourceUrl;
    final initialUri = Uri.tryParse(initialUrl);
    if (initialUri == null ||
        (initialUri.scheme != 'http' && initialUri.scheme != 'https')) {
      return initialUrl;
    }

    final client = _ensureClient();
    final probe = await _probeUpstream(client, initialUri);
    if (_closed || probe == null || probe.totalSize < minProxySize) {
      return initialUrl;
    }

    final server = await _ensureServer();
    if (_closed) return initialUrl;

    final sessionId = '${++_nextSessionId}';
    final session = _ProxySession(
      id: sessionId,
      sourceUrl: sourceUrl,
      upstreamUri: probe.finalUri,
      totalSize: probe.totalSize,
      contentType: probe.contentType,
      client: client,
      userAgent: userAgent,
      maxConcurrency: maxConcurrency,
      chunkSize: chunkSize,
      prefetchChunks: prefetchChunks,
      maxCachedChunks: maxCachedChunks,
      resolveDirectUrl: resolveDirectUrl,
      retryBackoff: retryBackoff,
      refreshCooldown: refreshCooldown,
    );
    _session = session;

    final filename = _extractFilename(sourceUrl, probe.finalUri);
    final encodedName = Uri.encodeComponent(filename);
    return 'http://127.0.0.1:${server.port}/stream/$sessionId/$encodedName';
  }

  /// 停止当前会话，取消所有在途上游请求并释放缓存内存。
  Future<void> reset() async {
    final prev = _session;
    _session = null;
    if (prev != null) {
      await prev.dispose();
    }
  }

  /// 彻底关闭本地代理服务器与上游连接池。
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await reset();
    final server = _server;
    _server = null;
    if (server != null) {
      await server.close(force: true);
    }
    final client = _client;
    _client = null;
    client?.close(force: true);
  }

  HttpClient _ensureClient() {
    return _client ??= HttpClient()
      ..userAgent = userAgent
      ..autoUncompress = false
      ..connectionTimeout = const Duration(seconds: 10)
      ..idleTimeout = const Duration(seconds: 30)
      // 严格对齐 maxConcurrency，避免探活或复用池多开出第 4 条连接触发 115 的 403
      ..maxConnectionsPerHost = maxConcurrency;
  }

  Future<HttpServer> _ensureServer() async {
    final existing = _server;
    if (existing != null) return existing;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    unawaited(
      server.forEach((request) {
        unawaited(_handleRequest(request));
      }),
    );
    return server;
  }

  Future<String?> _safeResolve(String sourceUrl) async {
    final resolver = resolveDirectUrl;
    if (resolver == null) return null;
    try {
      return await resolver(sourceUrl);
    } on Object {
      return null;
    }
  }

  Future<({Uri finalUri, int totalSize, String contentType})?> _probeUpstream(
    HttpClient client,
    Uri uri,
  ) async {
    try {
      final request = await client
          .getUrl(uri)
          .timeout(const Duration(seconds: 8));
      request.followRedirects = true;
      request.maxRedirects = 5;
      request.headers
        ..set(HttpHeaders.userAgentHeader, userAgent)
        ..set(HttpHeaders.rangeHeader, 'bytes=0-0')
        ..set(HttpHeaders.acceptEncodingHeader, 'identity');
      final response = await request.close().timeout(
        const Duration(seconds: 8),
      );
      try {
        if (response.statusCode != HttpStatus.partialContent) return null;
        final totalSize = parseContentRangeTotal(
          response.headers.value(HttpHeaders.contentRangeHeader),
        );
        if (totalSize == null || totalSize <= 0) return null;
        var finalUri = uri;
        for (final redirect in response.redirects) {
          finalUri = finalUri.resolveUri(redirect.location);
        }
        final contentType =
            response.headers.value(HttpHeaders.contentTypeHeader) ??
            'application/octet-stream';
        return (
          finalUri: finalUri,
          totalSize: totalSize,
          contentType: contentType,
        );
      } finally {
        await response.drain<void>().catchError((Object _) {});
      }
    } on Object {
      return null;
    }
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final session = _session;
    final segments = request.uri.pathSegments;
    if (session == null ||
        segments.length < 2 ||
        segments[0] != 'stream' ||
        segments[1] != session.id) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close().catchError((Object _) {});
      return;
    }
    await session.handleRequest(request);
  }

  static String _extractFilename(String sourceUrl, Uri fallbackUri) {
    for (final raw in [sourceUrl, fallbackUri.toString()]) {
      final uri = Uri.tryParse(raw);
      if (uri != null && uri.pathSegments.isNotEmpty) {
        final last = uri.pathSegments.last.trim();
        if (last.isNotEmpty) return last;
      }
    }
    return 'video.mkv';
  }
}

enum _ChunkState { pending, downloading, complete, failed, cancelled }

class _ChunkSlot {
  _ChunkSlot({
    required this.index,
    required this.startOffset,
    required this.expectedLength,
  });

  final int index;
  final int startOffset;
  final int expectedLength;

  Uint8List? buffer;
  int received = 0;
  _ChunkState state = _ChunkState.pending;
  Object? error;
  int readers = 0;

  HttpClientRequest? activeRequest;
  StreamSubscription<List<int>>? activeSubscription;
  Completer<void>? activeDone;

  final List<Completer<void>> _waiters = [];

  bool get isComplete => state == _ChunkState.complete;
  bool get isDownloading => state == _ChunkState.downloading;

  void notifyWaiters() {
    if (_waiters.isEmpty) return;
    final list = List<Completer<void>>.of(_waiters);
    _waiters.clear();
    for (final waiter in list) {
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  Future<void> waitForChange() {
    final c = Completer<void>();
    _waiters.add(c);
    return c.future;
  }

  void abortDownload() {
    if (state == _ChunkState.downloading || state == _ChunkState.pending) {
      state = _ChunkState.cancelled;
    }
    final done = activeDone;
    activeDone = null;
    if (done != null && !done.isCompleted) {
      done.complete();
    }
    final sub = activeSubscription;
    activeSubscription = null;
    if (sub != null) {
      unawaited(sub.cancel().catchError((Object _) {}));
    }
    final req = activeRequest;
    activeRequest = null;
    if (req != null) {
      try {
        req.abort();
      } on Object {
        // 忽略已关闭请求的 abort 异常
      }
    }
    buffer = null;
    received = 0;
    notifyWaiters();
  }
}

class _ActiveReader {
  _ActiveReader({
    required this.id,
    required this.currentChunk,
    required this.endChunk,
    required this.allowSpeculativePrefetch,
    required this.prefetchRampBytes,
  });

  final int id;
  int currentChunk;
  final int endChunk;
  final bool allowSpeculativePrefetch;

  /// 读者已顺序消费的字节数：达到阈值后才开启多路向后预取，
  /// 避免 mpv 开播探测头部/尾部 MKV Cues（只读几十 KB 就断开）时白白拉起并中止多条连接。
  int bytesServed = 0;
  final int prefetchRampBytes;
  bool closed = false;

  bool get speculativePrefetch =>
      allowSpeculativePrefetch && bytesServed >= prefetchRampBytes;
}

/// 滑动时间窗实时速率计（最近 2 秒）。
class _SpeedMeter {
  static const _windowMs = 2000;
  final Queue<({int tsMs, int bytes})> _samples = Queue();
  int _windowBytes = 0;

  void record(int bytes) {
    if (bytes <= 0) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    _samples.addLast((tsMs: now, bytes: bytes));
    _windowBytes += bytes;
    _prune(now);
  }

  double get bytesPerSecond {
    final now = DateTime.now().millisecondsSinceEpoch;
    _prune(now);
    if (_windowBytes <= 0 || _samples.isEmpty) return 0;
    final oldest = _samples.first.tsMs;
    final spanMs = math.max(250, math.min(_windowMs, now - oldest));
    return _windowBytes * 1000.0 / spanMs;
  }

  void _prune(int now) {
    final cutoff = now - _windowMs;
    while (_samples.isNotEmpty && _samples.first.tsMs < cutoff) {
      _windowBytes -= _samples.removeFirst().bytes;
    }
    if (_windowBytes < 0) _windowBytes = 0;
  }
}

class _ProxySession {
  _ProxySession({
    required this.id,
    required this.sourceUrl,
    required this.upstreamUri,
    required this.totalSize,
    required this.contentType,
    required this.client,
    required this.userAgent,
    required this.maxConcurrency,
    required this.chunkSize,
    required this.prefetchChunks,
    required this.maxCachedChunks,
    required this.resolveDirectUrl,
    required this.retryBackoff,
    required this.refreshCooldown,
  }) : totalChunks = (totalSize + chunkSize - 1) ~/ chunkSize,
       effectiveConcurrency = maxConcurrency;

  final String id;
  final String sourceUrl;
  Uri upstreamUri;
  final int totalSize;
  final int totalChunks;
  final String contentType;
  final HttpClient client;
  final String userAgent;
  final int maxConcurrency;
  int effectiveConcurrency;
  final int chunkSize;
  final int prefetchChunks;
  final int maxCachedChunks;
  final DirectUrlResolver? resolveDirectUrl;
  final Duration retryBackoff;
  final Duration refreshCooldown;

  final _SpeedMeter speedMeter = _SpeedMeter();
  final LinkedHashMap<int, _ChunkSlot> _cache = LinkedHashMap();
  final Set<int> _activeDownloads = <int>{};
  final List<_ActiveReader> _readers = <_ActiveReader>[];

  int _nextReaderId = 0;
  bool _disposed = false;
  Future<Uri?>? _refreshInFlight;
  DateTime? _lastRefreshAt;

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    for (final reader in _readers) {
      reader.closed = true;
    }
    _readers.clear();
    final slots = List<_ChunkSlot>.of(_cache.values);
    _cache.clear();
    for (final slot in slots) {
      slot.abortDownload();
    }
    _activeDownloads.clear();
  }

  Future<void> handleRequest(HttpRequest request) async {
    final response = request.response;
    response.bufferOutput = false;

    if (request.method != 'GET' && request.method != 'HEAD') {
      response.statusCode = HttpStatus.methodNotAllowed;
      response.headers.set(HttpHeaders.allowHeader, 'GET, HEAD');
      await response.close().catchError((Object _) {});
      return;
    }

    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
    final parsed = parseByteRange(rangeHeader, totalSize);
    if (parsed == null) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes */$totalSize',
      );
      await response.close().catchError((Object _) {});
      return;
    }

    final start = parsed.start;
    final end = parsed.end;
    final length = end - start + 1;

    response.statusCode = parsed.isPartial
        ? HttpStatus.partialContent
        : HttpStatus.ok;
    response.headers
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..set(HttpHeaders.contentTypeHeader, contentType)
      ..set(HttpHeaders.contentLengthHeader, length.toString());
    if (parsed.isPartial) {
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/$totalSize',
      );
    }

    if (request.method == 'HEAD') {
      await response.close().catchError((Object _) {});
      return;
    }

    final startChunk = start ~/ chunkSize;
    final endChunk = end ~/ chunkSize;
    // 明确的小区间 Range（例如探测头部或尾部的 MKV Cues）不做向后激进预取，
    // 避免浪费 115 并发槽位。
    final allowSpeculative = length > chunkSize;
    final rampBytes = math.min(256 * 1024, chunkSize ~/ 2);
    final reader = _ActiveReader(
      id: ++_nextReaderId,
      currentChunk: startChunk,
      endChunk: endChunk,
      allowSpeculativePrefetch: allowSpeculative,
      prefetchRampBytes: rampBytes,
    );
    _readers.add(reader);

    // 监听对端提前断开（mpv seek 时会立即关闭旧 socket），及时取消无用预取
    unawaited(
      response.done.then(
        (_) {
          reader.closed = true;
          _pump();
        },
        onError: (Object _) {
          reader.closed = true;
          _pump();
        },
      ),
    );

    try {
      var cursor = start;
      var unflushedBytes = 0;
      const flushThreshold = 256 * 1024;

      while (cursor <= end && !reader.closed && !_disposed) {
        final chunkIndex = cursor ~/ chunkSize;
        reader.currentChunk = chunkIndex;
        final slot = _acquireSlot(chunkIndex);
        slot.readers++;
        _pump();

        try {
          final chunkEndOffset = math.min(
            slot.startOffset + slot.expectedLength - 1,
            end,
          );
          while (cursor <= chunkEndOffset && !reader.closed && !_disposed) {
            final relativePos = cursor - slot.startOffset;
            final wantedEnd = chunkEndOffset - slot.startOffset + 1;

            if (slot.received > relativePos && slot.buffer != null) {
              final availableEnd = math.min(slot.received, wantedEnd);
              final slice = Uint8List.sublistView(
                slot.buffer!,
                relativePos,
                availableEnd,
              );
              response.add(slice);
              cursor += slice.length;
              final wasPrefetching = reader.speculativePrefetch;
              reader.bytesServed += slice.length;
              if (!wasPrefetching && reader.speculativePrefetch) {
                _pump();
              }
              unflushedBytes += slice.length;
              if (unflushedBytes >= flushThreshold) {
                await response.flush();
                unflushedBytes = 0;
              }
              continue;
            }

            if (slot.state == _ChunkState.complete) {
              // 正常情况下 complete 时 received == expectedLength；若上游提前截断则报错
              throw const HttpException('Upstream chunk truncated');
            }
            if (slot.state == _ChunkState.failed) {
              throw slot.error ?? const HttpException('Upstream chunk failed');
            }
            if (slot.state == _ChunkState.cancelled) {
              break;
            }

            // 当前块尚未有新字节到达：先 flush 已有数据，再等下一批字节到达
            if (unflushedBytes > 0) {
              await response.flush();
              unflushedBytes = 0;
            }
            await slot.waitForChange();
          }
          // 切到下一块前 flush，确保底层 socket 已拷走当前 slice，释放 slot 引用安全
          if (unflushedBytes > 0 && !reader.closed && !_disposed) {
            await response.flush();
            unflushedBytes = 0;
          }
        } finally {
          slot.readers--;
          _touchLru(slot);
        }
      }
      if (!reader.closed && !_disposed) {
        await response.close();
      }
    } on Object {
      // mpv seek/关闭播放器断开连接时安静收尾
      try {
        await response.close();
      } on Object {
        // 忽略重复关闭或断连异常
      }
    } finally {
      reader.closed = true;
      _readers.remove(reader);
      _pump();
    }
  }

  _ChunkSlot _acquireSlot(int index) {
    final existing = _cache[index];
    if (existing != null &&
        existing.state != _ChunkState.failed &&
        existing.state != _ChunkState.cancelled) {
      _touchLru(existing);
      return existing;
    }
    final startOffset = index * chunkSize;
    final expectedLength = math.min(chunkSize, totalSize - startOffset);
    final slot = _ChunkSlot(
      index: index,
      startOffset: startOffset,
      expectedLength: expectedLength,
    );
    _cache[index] = slot;
    return slot;
  }

  void _touchLru(_ChunkSlot slot) {
    if (_cache[slot.index] == slot) {
      _cache.remove(slot.index);
      _cache[slot.index] = slot;
    }
  }

  Set<int> _desiredChunks() {
    final desired = <int>{};
    for (final reader in _readers) {
      if (reader.closed) continue;
      final ahead = reader.speculativePrefetch ? prefetchChunks : 0;
      final last = math.min(reader.endChunk, reader.currentChunk + ahead);
      for (var i = reader.currentChunk; i <= last; i++) {
        desired.add(i);
      }
    }
    return desired;
  }

  void _pump() {
    if (_disposed) return;

    final desired = _desiredChunks();

    // 1. 取消已经滑出全部活跃窗口、且无人正在读的在途下载，尽早把连接槽位让给新位置
    for (final index in List<int>.of(_activeDownloads)) {
      final slot = _cache[index];
      if (slot == null) continue;
      if (slot.readers == 0 && !desired.contains(index)) {
        _cache.remove(index);
        slot.abortDownload();
      }
    }

    // 2. 按优先级填满并发槽位（全局严格 <= effectiveConcurrency）
    while (_activeDownloads.length < effectiveConcurrency) {
      final nextIndex = _pickNextChunkToDownload();
      if (nextIndex == null) break;
      final slot = _acquireSlot(nextIndex);
      if (slot.isComplete || slot.isDownloading) continue;
      _evictLru(desired);
      _startDownload(slot);
    }
  }

  int? _pickNextChunkToDownload() {
    // 优先级 1：正在被读者等待的块（首块低延迟）
    int? urgent;
    for (final slot in _cache.values) {
      if (slot.readers > 0 &&
          slot.state == _ChunkState.pending &&
          !_activeDownloads.contains(slot.index)) {
        if (urgent == null || slot.index < urgent) {
          urgent = slot.index;
        }
      }
    }
    if (urgent != null) return urgent;

    // 优先级 2：从最新活跃读者（如刚 seek 后的播放请求）开始按顺序预取
    for (final reader in _readers.reversed) {
      if (reader.closed) continue;
      final ahead = reader.speculativePrefetch ? prefetchChunks : 0;
      final last = math.min(reader.endChunk, reader.currentChunk + ahead);
      for (var i = reader.currentChunk; i <= last; i++) {
        if (_activeDownloads.contains(i)) continue;
        final existing = _cache[i];
        if (existing != null &&
            (existing.isComplete || existing.isDownloading)) {
          continue;
        }
        return i;
      }
    }
    return null;
  }

  void _evictLru(Set<int> protected) {
    if (_cache.length <= maxCachedChunks) return;
    final candidates = List<int>.of(_cache.keys);
    for (final key in candidates) {
      if (_cache.length <= maxCachedChunks) break;
      final slot = _cache[key];
      if (slot == null) continue;
      if (slot.readers > 0 ||
          _activeDownloads.contains(key) ||
          protected.contains(key)) {
        continue;
      }
      _cache.remove(key);
      slot.buffer = null;
    }
  }

  void _startDownload(_ChunkSlot slot) {
    slot.state = _ChunkState.downloading;
    slot.buffer ??= Uint8List(slot.expectedLength);
    slot.received = 0;
    slot.error = null;
    _activeDownloads.add(slot.index);
    unawaited(_runDownload(slot));
  }

  Future<void> _runDownload(_ChunkSlot slot) async {
    const maxAttempts = 4;
    try {
      for (var attempt = 1; attempt <= maxAttempts; attempt++) {
        if (_disposed || slot.state == _ChunkState.cancelled) return;
        try {
          final status = await _downloadOnce(slot);
          if (_disposed || slot.state == _ChunkState.cancelled) return;
          if (status == HttpStatus.partialContent || status == HttpStatus.ok) {
            slot.state = _ChunkState.complete;
            slot.notifyWaiters();
            return;
          }
          // 403/429 在多路并发时通常是上游单链并发上限（如 115 限 3 路或旧连接未释放）：
          // 先降一档并发避免持续撞 403；若已降至单路或收到 401/410 则刷新 302 直链。
          if ((status == HttpStatus.unauthorized ||
                  status == HttpStatus.forbidden ||
                  status == HttpStatus.gone ||
                  status == HttpStatus.tooManyRequests) &&
              attempt < maxAttempts) {
            final isConcurrencyLimit =
                (status == HttpStatus.forbidden ||
                    status == HttpStatus.tooManyRequests) &&
                effectiveConcurrency > 1;
            if (isConcurrencyLimit) {
              effectiveConcurrency = math.max(1, effectiveConcurrency - 1);
            }
            await Future<void>.delayed(retryBackoff * attempt);
            if (_disposed || slot.state == _ChunkState.cancelled) return;
            if (!isConcurrencyLimit || attempt >= 2) {
              await _refreshDirectUrl();
            }
            continue;
          }
          throw HttpException('Upstream returned HTTP $status');
        } on Object catch (err) {
          if (_disposed || slot.state == _ChunkState.cancelled) return;
          if (attempt < maxAttempts) {
            await Future<void>.delayed(retryBackoff * attempt);
            continue;
          }
          slot.error = err;
          slot.state = _ChunkState.failed;
          slot.buffer = null;
          slot.notifyWaiters();
          if (_cache[slot.index] == slot) {
            _cache.remove(slot.index);
          }
          return;
        }
      }
    } finally {
      slot.activeRequest = null;
      slot.activeSubscription = null;
      slot.activeDone = null;
      _activeDownloads.remove(slot.index);
      _pump();
    }
  }

  Future<int> _downloadOnce(_ChunkSlot slot) async {
    final rangeStart = slot.startOffset + slot.received;
    final rangeEnd = slot.startOffset + slot.expectedLength - 1;
    if (rangeStart > rangeEnd) return HttpStatus.partialContent;

    final request = await client
        .getUrl(upstreamUri)
        .timeout(const Duration(seconds: 12));
    if (_disposed || slot.state == _ChunkState.cancelled) {
      request.abort();
      return 0;
    }
    slot.activeRequest = request;
    request.followRedirects = true;
    request.maxRedirects = 5;
    request.headers
      ..set(HttpHeaders.userAgentHeader, userAgent)
      ..set(HttpHeaders.rangeHeader, 'bytes=$rangeStart-$rangeEnd')
      ..set(HttpHeaders.acceptEncodingHeader, 'identity');

    final response = await request.close().timeout(const Duration(seconds: 15));
    if (_disposed || slot.state == _ChunkState.cancelled) {
      await response.drain<void>().catchError((Object _) {});
      return 0;
    }

    final status = response.statusCode;
    if (status != HttpStatus.partialContent && status != HttpStatus.ok) {
      await response.drain<void>().catchError((Object _) {});
      return status;
    }

    // 上游返回 200（忽略了 Range）仅当 rangeStart == 0 时可接受
    if (status == HttpStatus.ok && rangeStart != 0) {
      await response.drain<void>().catchError((Object _) {});
      throw const HttpException('Upstream ignored Range header');
    }

    final done = Completer<void>();
    slot.activeDone = done;
    final buffer = slot.buffer;
    if (buffer == null) {
      await response.drain<void>().catchError((Object _) {});
      return 0;
    }

    Timer? idleTimer;
    void armIdleTimer() {
      idleTimer?.cancel();
      idleTimer = Timer(const Duration(seconds: 15), () {
        if (!done.isCompleted) {
          done.completeError(
            TimeoutException('Upstream chunk ${slot.index} stalled'),
          );
        }
      });
    }

    armIdleTimer();
    var streamEnded = false;
    final sub = response.listen(
      (data) {
        if (_disposed || slot.state == _ChunkState.cancelled) return;
        armIdleTimer();
        final remaining = slot.expectedLength - slot.received;
        if (remaining <= 0) {
          // 仅当上游返回 200 全量流时才提前截断；206 响应必须等 onDone 自然结束，
          // 否则 sub.cancel() 会破坏 HttpClient 的 Keep-Alive 连接复用并发送 TCP RST。
          if (status == HttpStatus.ok && !done.isCompleted) {
            done.complete();
          }
          return;
        }
        final toCopy = math.min(data.length, remaining);
        buffer.setRange(slot.received, slot.received + toCopy, data);
        slot.received += toCopy;
        speedMeter.record(toCopy);
        slot.notifyWaiters();
        if (status == HttpStatus.ok &&
            slot.received >= slot.expectedLength &&
            !done.isCompleted) {
          done.complete();
        }
      },
      onDone: () {
        streamEnded = true;
        if (!done.isCompleted) done.complete();
      },
      onError: (Object err, StackTrace st) {
        streamEnded = true;
        if (!done.isCompleted) done.completeError(err, st);
      },
      cancelOnError: true,
    );
    slot.activeSubscription = sub;

    try {
      await done.future;
    } finally {
      idleTimer?.cancel();
      if (slot.activeDone == done) {
        slot.activeDone = null;
      }
      if (slot.activeSubscription == sub) {
        slot.activeSubscription = null;
      }
      // 正常读到 EOF（streamEnded == true）时不调用 sub.cancel()，让底层 TCP/TLS
      // 连接干净地回到 Keep-Alive 连接池被下一块复用。
      if (!streamEnded) {
        await sub.cancel().catchError((Object _) {});
      }
    }

    if (_disposed || slot.state == _ChunkState.cancelled) return 0;
    if (slot.received < slot.expectedLength) {
      throw HttpException(
        'Incomplete chunk ${slot.index}: ${slot.received}/${slot.expectedLength}',
      );
    }
    return status;
  }

  Future<Uri?> _refreshDirectUrl() async {
    final resolver = resolveDirectUrl;
    if (resolver == null || _disposed) return null;

    final now = DateTime.now();
    if (_lastRefreshAt != null &&
        now.difference(_lastRefreshAt!) < refreshCooldown) {
      return upstreamUri;
    }

    final existing = _refreshInFlight;
    if (existing != null) return existing;

    final future = () async {
      try {
        final resolved = await resolver(sourceUrl);
        if (resolved != null && resolved.isNotEmpty) {
          final parsed = Uri.tryParse(resolved);
          if (parsed != null &&
              (parsed.scheme == 'http' || parsed.scheme == 'https')) {
            upstreamUri = parsed;
            _lastRefreshAt = DateTime.now();
            return parsed;
          }
        }
      } on Object {
        // 刷新失败时保留原直链
      } finally {
        _refreshInFlight = null;
      }
      return null;
    }();
    _refreshInFlight = future;
    return future;
  }
}
