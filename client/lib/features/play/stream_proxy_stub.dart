/// 预解析 302 跳转并返回直链的回调（失败时可返回原地址或 null）。
typedef DirectUrlResolver = Future<String?> Function(String sourceUrl);

/// 本地多线程 Range 预取代理（Web 端无 `dart:io` 监听能力，直接退回原地址）。
class LocalStreamProxy {
  LocalStreamProxy({
    this.maxConcurrency = 3,
    this.chunkSize = 4 * 1024 * 1024,
    this.prefetchChunks = 5,
    this.maxCachedChunks = 12,
    this.minProxySize = 2 * 1024 * 1024,
    this.userAgent = 'libmpv',
    this.resolveDirectUrl,
  });

  final int maxConcurrency;
  final int chunkSize;
  final int prefetchChunks;
  final int maxCachedChunks;
  final int minProxySize;
  final String userAgent;
  final DirectUrlResolver? resolveDirectUrl;

  /// 最近窗口内的上游实时下载速度（字节/秒）。
  double get bytesPerSecond => 0;

  /// 当前是否正通过本地并发代理提供媒体流。
  bool get active => false;

  /// 当前生效的最大上游并发数（遇到 403/429 时会自动降档）。
  int get effectiveConcurrency => 0;

  /// Web 端不做本地代理，直接返回原地址或已预解析的直链。
  Future<String> prepare(String sourceUrl, {String? resolvedUrl}) async =>
      resolvedUrl ?? sourceUrl;

  /// 停止当前会话并释放所有上游连接与缓存。
  Future<void> reset() async {}

  /// 关闭本地代理服务。
  Future<void> close() async {}
}
