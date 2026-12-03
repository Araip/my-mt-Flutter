import 'package:flutter/material.dart';

import '../services/image_request_headers.dart';

/// 站点图片：统一走 `Image.network` + 站点请求头。
///
/// ## 为什么不用 cached_network_image
///
/// `CachedNetworkImage` 把响应写进**磁盘**缓存时**不校验 content-type**。
/// 这个站点在 WAF 后面：只要有一次请求被判可疑，返回的就是一段 HTML
/// （307 跳回自己，或一张挑战页）。那份 HTML 会被当成「200 的图片」写进
/// 磁盘，之后即使请求条件恢复正常，也一直命中脏缓存、解码失败 —— 表现就是
/// 图永远出不来，而且**清 App 数据才能恢复**。
///
/// `Image.network` 走 Flutter 的内存 ImageCache：加载失败不入缓存，下一次
/// 自然会重新请求。代价是没有磁盘缓存，滚动时可能重下，但「能看见」优先。
///
/// ## 为什么一定要带 Referer
///
/// 图片 CDN（`icdn.binmt.cc` / `cdn.binmt.cc`）前置了阿里云 ESA。实测：
///
/// | 请求头 | 结果 |
/// |---|---|
/// | 无 Referer | `307`，`location` 指向**自己** → Dart 抛 Redirect loop |
/// | 带 `Referer: https://bbs.binmt.cc/` | `200`，直接返回原图 |
///
/// 也就是说 Referer 是放行条件，**Cookie 反而不重要**（带不带都 200）。
/// `ImageRequestHeaders.headersFor` 负责补齐这些头。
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

  @override
  State<SiteImage> createState() => _SiteImageState();
}

class _SiteImageState extends State<SiteImage> {
  late NetworkImage _provider;

  /// 重试次数，参与 [Image] 的 key。
  ///
  /// 只 evict 缓存是不够的：`Image` 的 `didUpdateWidget` 用 `widget.image !=
  /// oldWidget.image` 决定要不要重新 resolve，而 `NetworkImage` 的
  /// `operator ==` 只比 url 和 scale —— 两次是「相等」的，于是它什么都不做，
  /// 界面原样停在错误态。换 key 会重建 State，`initState` 里才会重新 resolve。
  int _attempt = 0;

  @override
  void initState() {
    super.initState();
    _provider = _buildProvider();
  }

  @override
  void didUpdateWidget(covariant SiteImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _provider = _buildProvider();
      _attempt = 0;
    }
  }

  NetworkImage _buildProvider() => NetworkImage(
        widget.url,
        headers: ImageRequestHeaders.headersFor(widget.url),
      );

  /// 从内存缓存里踢掉这一条，下一次 build 才会真的重新发起请求。
  void _retry() {
    PaintingBinding.instance.imageCache.evict(_provider);
    setState(() {
      _attempt++;
      _provider = _buildProvider();
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    Widget placeholder() => Container(
          width: widget.width,
          height: widget.height ?? widget.placeholderHeight,
          color: scheme.surfaceContainerHighest,
          alignment: Alignment.center,
          child: Icon(
            Icons.image_outlined,
            color: scheme.onSurfaceVariant.withValues(alpha: 0.45),
            size: 22,
          ),
        );

    if (widget.url.trim().isEmpty) {
      return ClipRRect(borderRadius: widget.radius, child: placeholder());
    }

    return ClipRRect(
      borderRadius: widget.radius,
      child: Image.network(
        widget.url,
        // key 参与重试：见 [_SiteImageState._attempt] 的说明。
        key: ValueKey<String>('${widget.url}#$_attempt'),
        width: widget.width,
        height: widget.height,
        fit: widget.fit,
        filterQuality: widget.filterQuality,
        cacheWidth: widget.cacheWidth,
        gaplessPlayback: true,
        headers: ImageRequestHeaders.headersFor(widget.url),
        errorBuilder: (_, __, ___) => GestureDetector(
          // 点一下重新请求：不用清缓存、不用重启 App。
          onTap: _retry,
          behavior: HitTestBehavior.opaque,
          child: Container(
            width: widget.width,
            height: widget.height ?? widget.placeholderHeight,
            color: scheme.surfaceContainerHighest,
            alignment: Alignment.center,
            child: Icon(
              Icons.refresh_rounded,
              color: scheme.onSurfaceVariant.withValues(alpha: 0.65),
              size: 22,
            ),
          ),
        ),
        loadingBuilder: (context, child, progress) {
          if (progress == null) return child;
          final total = progress.expectedTotalBytes;
          final value =
              total == null ? null : progress.cumulativeBytesLoaded / total;
          final box = Stack(
            fit: StackFit.expand,
            children: [
              placeholder(),
              if (value != null)
                Center(
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      value: value,
                      color: scheme.primary,
                    ),
                  ),
                ),
            ],
          );
          final limit = widget.placeholderHeight;
          if (limit == null) return box;
          return SizedBox(
            width: widget.width,
            height: limit,
            child: box,
          );
        },
      ),
    );
  }
}
