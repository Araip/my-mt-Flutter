import 'package:flutter/material.dart';

import '../services/image_request_headers.dart';

/// 站点图片：统一走 `Image.network` 的 ImageStream + 站点请求头。
///
/// ## 为什么不用 cached_network_image
///
/// `CachedNetworkImage` 把响应写进**磁盘**缓存时**不校验 content-type**。
/// 这个站点在 WAF 后面：只要有一次请求被判可疑，返回的就是一段 HTML
/// （307 跳回自己，或一张挑战页）。那份 HTML 会被当成「200 的图片」写进
/// 磁盘，之后即使请求条件恢复正常，也一直命中脏缓存、解码失败。
///
/// 这里走 Flutter 的内存 ImageCache：加载失败不入缓存，下一次自然会重新请求。
///
/// ## 为什么要自己管 ImageStream
///
/// Discuz 的附件图（`forum.php?mod=image&aid=...`）在**凭证不足**时不会报错，
/// 而是返回一张 **1×1 透明 GIF**，HTTP 200、Content-Type 也正常。任何只看
/// `errorBuilder` 的实现都会把它当成功，最终在界面上留下一块和卡片底色融为
/// 一体的空白 —— 用户看到的就是「图没了」，没有任何线索。
///
/// 自己监听 [ImageStream] 才能拿到解码后的真实宽高，把这种「伪成功」识别出来，
/// 明确显示成「图片为空」。这一条是本项目排查了几轮才定位到的关键。
class SiteImage extends StatefulWidget {
  const SiteImage({
    super.key,
    required this.url,
    this.width,
    this.height,
    this.fit = BoxFit.cover,
    this.radius = BorderRadius.zero,
    this.cacheWidth,
    this.placeholderHeight,
    this.filterQuality = FilterQuality.low,
    this.showHint = true,
  });

  final String url;
  final double? width;
  final double? height;
  final BoxFit fit;
  final BorderRadius radius;

  /// 按目标宽度解码，避免 3768px 的截图整张进内存。
  final int? cacheWidth;

  /// 加载中/失败时占位块的高度。为空则沿用父级约束。
  final double? placeholderHeight;

  final FilterQuality filterQuality;

  /// 是否在占位块里显示文字提示（缩略图太小可以不显示）。
  final bool showHint;

  @override
  State<SiteImage> createState() => _SiteImageState();
}

class _SiteImageState extends State<SiteImage> {
  late ImageProvider _provider;
  ImageStream? _stream;
  ImageStreamListener? _listener;

  ImageInfo? _frame;
  Object? _error;

  /// 服务器返回的是一张 1×1 之类的占位图（解码成功，但没有内容）。
  bool _placeholderImage = false;

  @override
  void initState() {
    super.initState();
    _provider = _buildProvider();
    ImageRequestHeaders.revision.addListener(_onCookieChanged);
  }

  bool _didResolve = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 依赖 MediaQuery/Theme 的 devicePixelRatio，必须放在这里首次 resolve；
    // 只在第一次做，避免主题/尺寸微调就整屏重新发请求。
    if (_didResolve) return;
    _didResolve = true;
    _resolve();
  }

  @override
  void didUpdateWidget(covariant SiteImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url ||
        oldWidget.cacheWidth != widget.cacheWidth) {
      _provider = _buildProvider();
      _resolve(clearFrame: true);
    }
  }

  @override
  void dispose() {
    ImageRequestHeaders.revision.removeListener(_onCookieChanged);
    _detach();
    _disposeFrame();
    super.dispose();
  }

  /// Cookie / 登录态变了：把当前这张图重来一次。
  ///
  /// `NetworkImage` 的 `operator ==` 只比 url 和 scale，**不比 headers**。
  /// 不主动重建的话，图片会一直停在「凭证不足时拿到的那张透明图」上。
  void _onCookieChanged() {
    if (!mounted) return;
    setState(() {
      _provider = _buildProvider();
    });
    _resolve();
  }

  ImageProvider _buildProvider() {
    final base = NetworkImage(
      widget.url,
      headers: ImageRequestHeaders.headersFor(widget.url),
    );
    final targetWidth = widget.cacheWidth;
    return targetWidth == null
        ? base
        : ResizeImage(base, width: targetWidth);
  }

  void _resolve({bool clearFrame = false}) {
    _detach();
    _error = null;
    _placeholderImage = false;
    if (clearFrame) _frame = null;

    // 空地址不 resolve：build 里会直接渲染「无图片地址」。
    if (widget.url.trim().isEmpty) return;

    final stream = _provider.resolve(createLocalImageConfiguration(context));
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (ImageInfo info, bool synchronous) {
        if (!mounted) return;
        // ImageInfo 带引用计数，自己持有时必须 clone 并在替换/销毁时释放，
        // 否则每次重试都会把上一张图的内存漏掉。
        final next = info.clone();
        setState(() {
          _frame = next;
          // 1×1 / 2×2 / 4×4 这类「空图」：Discuz 无权限时的占位。
          _placeholderImage = info.image.width <= 8 && info.image.height <= 8;
          _error = null;
        });
      },
      onError: (Object error, StackTrace? stack) {
        if (!mounted) return;
        setState(() {
          _error = error;
          _frame = null;
        });
      },
    );
    stream.addListener(listener);
    _stream = stream;
    _listener = listener;
  }

  void _disposeFrame() {
    _frame?.dispose();
    _frame = null;
  }

  void _detach() {
    final stream = _stream;
    final listener = _listener;
    if (stream != null && listener != null) {
      stream.removeListener(listener);
    }
    _stream = null;
    _listener = null;
  }

  void _retry() {
    PaintingBinding.instance.imageCache.evict(_provider);
    setState(() {
      _provider = _buildProvider();
    });
    _resolve();
  }

  /// 长按把地址和错误原因摊开，方便把「到底是哪张图、为什么空」反馈出去。
  void _showDetail(BuildContext context, String reason) {
    final detail = StringBuffer('$reason\n${widget.url}');
    if (_error != null) {
      detail.write('\n${_error.runtimeType}: $_error');
    }
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text(detail.toString()),
        duration: const Duration(seconds: 6),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    Widget box({required Widget child}) => Container(
          width: widget.width,
          height: widget.height ?? widget.placeholderHeight,
          color: scheme.surfaceContainerHighest,
          alignment: Alignment.center,
          child: child,
        );

    Widget hint(IconData icon, String text) => LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            // 列表里三列缩略图只有 110dp 宽，塞不下文字，只留图标。
            final narrow = constraints.maxWidth.isFinite &&
                constraints.maxWidth < 150;
            final withText = widget.showHint && !narrow;
            return GestureDetector(
              onTap: _retry,
              onLongPress: () => _showDetail(context, text),
              behavior: HitTestBehavior.opaque,
              child: box(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      icon,
                      size: 22,
                      color: scheme.onSurfaceVariant.withValues(alpha: 0.65),
                    ),
                    if (withText) ...[
                      const SizedBox(height: 4),
                      Text(
                        text,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 11,
                          color: scheme.onSurfaceVariant.withValues(alpha: 0.7),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            );
          },
        );

    final Widget content;
    if (widget.url.trim().isEmpty) {
      content = hint(Icons.image_outlined, '无图片地址');
    } else if (_error != null) {
      content = hint(Icons.refresh_rounded, '加载失败 · 点按重试');
    } else if (_placeholderImage) {
      // 解码成功但内容是 1×1：服务器给了占位图。
      // 未登录时这是 Discuz 的「凭据不足」占位，登录后才会返回真图。
      content = ImageRequestHeaders.isLoggedIn
          ? hint(Icons.broken_image_outlined, '图片为空 · 点按重试')
          : hint(Icons.lock_outline, '登录后可见 · 点按重试');
    } else if (_frame == null) {
      content = box(
        child: Icon(
          Icons.image_outlined,
          size: 22,
          color: scheme.onSurfaceVariant.withValues(alpha: 0.45),
        ),
      );
    } else {
      content = RawImage(
        image: _frame!.image,
        width: widget.width,
        height: widget.height,
        fit: widget.fit,
        filterQuality: widget.filterQuality,
      );
    }

    return ClipRRect(
      borderRadius: widget.radius,
      child: content,
    );
  }
}
