import 'dart:async' show unawaited;
import 'dart:io';
import 'package:flutter/material.dart';
import '../../services/backup/attachment_uri_resolver.dart';

/// Resolves any attachment, image, or network URI into the corresponding Flutter [ImageProvider]
/// via [AttachmentUriResolver], optionally wrapping it in a [ResizeImage] when [cacheWidth] > 0.
ImageProvider resolveAttachmentImageProvider(
  String rawUri, {
  int? cacheWidth,
  String? docsDirPath,
}) {
  final parsed = AttachmentUriResolver.parse(rawUri);
  final ImageProvider baseProvider;
  if (parsed.isRemote) {
    baseProvider = NetworkImage(parsed.cleanUri);
  } else if (parsed.isFlutterAsset) {
    baseProvider = AssetImage(parsed.assetPath);
  } else {
    final resolvedPath = AttachmentUriResolver.resolveLocalPathSync(
      rawUri,
      docsDirPath: docsDirPath,
    );
    baseProvider = FileImage(File(resolvedPath));
  }

  if (cacheWidth != null && cacheWidth > 0) {
    return ResizeImage(baseProvider, width: cacheWidth);
  }
  return baseProvider;
}

/// Ensures [AttachmentUriResolver] has initialized its documents directory cache when [rawUri]
/// relies on `attachment://` or a relative path, invoking [onComplete] once ready.
void warmAttachmentUriResolverIfNeeded(
  String rawUri,
  void Function() onComplete,
) {
  if (!AttachmentUriResolver.requiresAsyncDocsDir(rawUri)) return;
  unawaited(
    AttachmentUriResolver.ensureInitialized().whenComplete(onComplete),
  );
}

/// Canonical Flutter widget wrapper that provides the resolved [ImageProvider] for [imagePath].
///
/// Renders synchronously on frame 1 whenever [imagePath] is `file://`, `http(s)://`, `assets/`,
/// or [AttachmentUriResolver] is already initialized. When an `attachment://` URI is rendered cold
/// before the documents directory cache is ready, awaits initialization once before resolving
/// the local file so no premature broken relative-path read is dispatched.
class AttachmentUriImageBuilder extends StatefulWidget {
  final String imagePath;
  final int? cacheWidth;
  final Widget Function(BuildContext context, ImageProvider imageProvider)
      builder;
  final WidgetBuilder? loadingBuilder;

  const AttachmentUriImageBuilder({
    super.key,
    required this.imagePath,
    required this.builder,
    this.cacheWidth,
    this.loadingBuilder,
  });

  @override
  State<AttachmentUriImageBuilder> createState() =>
      _AttachmentUriImageBuilderState();
}

class _AttachmentUriImageBuilderState extends State<AttachmentUriImageBuilder> {
  bool _warmupFinished = false;
  String? _resolvedDocsDir;

  @override
  void initState() {
    super.initState();
    _startWarmupIfNeeded();
  }

  @override
  void didUpdateWidget(covariant AttachmentUriImageBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.imagePath != widget.imagePath) {
      _warmupFinished = false;
      _resolvedDocsDir = null;
      _startWarmupIfNeeded();
    }
  }

  void _startWarmupIfNeeded() {
    if (!AttachmentUriResolver.requiresAsyncDocsDir(widget.imagePath)) {
      return;
    }
    unawaited(
      AttachmentUriResolver.ensureInitialized().then((dirPath) {
        if (!mounted) return;
        setState(() {
          _resolvedDocsDir = dirPath;
          _warmupFinished = true;
        });
      }).catchError((_) {
        if (!mounted) return;
        setState(() {
          _warmupFinished = true;
        });
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_warmupFinished &&
        AttachmentUriResolver.requiresAsyncDocsDir(widget.imagePath)) {
      return widget.loadingBuilder?.call(context) ?? const SizedBox.shrink();
    }

    final provider = resolveAttachmentImageProvider(
      widget.imagePath,
      cacheWidth: widget.cacheWidth,
      docsDirPath: _resolvedDocsDir,
    );
    return widget.builder(context, provider);
  }
}
