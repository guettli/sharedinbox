import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show Factory, TargetPlatform, defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:sharedinbox/core/repositories/app_log_repository.dart';
import 'package:sharedinbox/core/utils/html_utils.dart';
import 'package:sharedinbox/core/utils/mailto_parser.dart';
import 'package:sharedinbox/ui/widgets/app_snackbar.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart'
    show PlatformWebViewController;

/// Synthetic origin the email document is loaded with.
///
/// `loadHtmlString` without a base URL maps to `loadDataWithBaseURL(null, …)`
/// on Android, which gives the document a null/opaque origin. Several Android
/// System WebView versions then refuse to fetch remote subresources from such a
/// document, so allowed remote images (e.g. `https://claude.ai/...png`) never
/// load even though our CSP permits them (issue #863). Handing the document a
/// concrete `https:` origin makes those loads behave as normal cross-origin
/// fetches. The host is deliberately non-resolvable so a stray navigation or
/// relative-URL fetch cannot leak to a real server.
@visibleForTesting
const String emailBaseUrl = 'https://email.invalid/';

/// Builds the full HTML document string for rendering an email body.
///
/// Forces `color-scheme: light` so that emails with black text remain readable
/// when the device is in dark mode — the WebView would otherwise apply a dark
/// background while leaving the email's own text colours unchanged.
@visibleForTesting
String buildEmailHtml(String htmlBody, {bool loadRemoteImages = false}) {
  final imgSrc = loadRemoteImages ? 'https: http: data: blob:' : 'data: blob:';
  // script-src 'none' blocks page scripts; JS mode stays unrestricted so the
  // controller can call runJavaScriptReturningResult for height measurement.
  const cspBase = "default-src 'none'; "
      "style-src 'unsafe-inline'; "
      "script-src 'none'; "
      "object-src 'none'; "
      "font-src 'none'";
  final csp = '$cspBase; img-src $imgSrc';

  return '''<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light">
<meta http-equiv="Content-Security-Policy" content="$csp">
<style>
html { background-color: #ffffff; }
body { margin: 0; padding: 0; font-family: sans-serif; word-break: break-word; overflow-x: hidden; color-scheme: light; background-color: #ffffff; color: #000000; }
img { max-width: 100%; height: auto; }
a { color: #1976D2; }
* { box-sizing: border-box; max-width: 100%; }
table { width: 100%; border-collapse: collapse; }
td, th { overflow-wrap: break-word; word-break: break-word; }
pre { white-space: pre-wrap; word-break: break-word; overflow-x: auto; }
</style>
</head>
<body>
$htmlBody
</body>
</html>''';
}

/// Renders an HTML email body securely.
///
/// On Android the content is displayed in a WebView with JavaScript blocked
/// via CSP and remote images blocked until the user opts in.  Link taps show
/// a confirmation dialog that highlights the registered domain to aid phishing
/// detection.
///
/// On Linux (where webview_flutter has no platform support) the HTML is
/// converted to plain text and shown in a [SelectableText] widget.
class SecureEmailWebView extends ConsumerStatefulWidget {
  const SecureEmailWebView({
    super.key,
    required this.htmlBody,
    this.loadRemoteImages = false,
  });

  final String htmlBody;
  final bool loadRemoteImages;

  @override
  ConsumerState<SecureEmailWebView> createState() => _SecureEmailWebViewState();
}

class _SecureEmailWebViewState extends ConsumerState<SecureEmailWebView> {
  // Null on Linux where WebView is unavailable.
  WebViewController? _controller;
  double _height = 300;

  /// Whether text in the mail is selected; then the WebView takes every
  /// gesture ([emailWebViewGestureRecognizers]), so the selection handles
  /// can be dragged (#1475).
  bool _selecting = false;

  @override
  void initState() {
    super.initState();
    if (!Platform.isLinux) {
      final c = WebViewController();
      unawaited(c.setJavaScriptMode(JavaScriptMode.unrestricted));
      // Opaque light base so email bodies that don't paint their own
      // background (e.g. a full HTML document whose nested <body> carries a
      // dark inline background) fall through to white, not the dark Scaffold
      // behind a transparent surface — which rendered as a solid black body in
      // dark mode (issue #861).
      unawaited(c.setBackgroundColor(Colors.white));
      unawaited(
        c.addJavaScriptChannel(
          emailSelectionChannel,
          onMessageReceived: (message) {
            final selecting = message.message == '1';
            if (selecting == _selecting || !mounted) return;
            setState(() => _selecting = selecting);
          },
        ),
      );
      unawaited(
        c.setNavigationDelegate(
          NavigationDelegate(
            onNavigationRequest: _handleNavigation,
            onPageFinished: _onPageFinished,
          ),
        ),
      );
      unawaited(c.loadHtmlString(_buildHtml(), baseUrl: emailBaseUrl));
      _controller = c;
    }
  }

  @override
  void didUpdateWidget(SecureEmailWebView old) {
    super.didUpdateWidget(old);
    if (old.htmlBody != widget.htmlBody ||
        old.loadRemoteImages != widget.loadRemoteImages) {
      if (_controller != null) {
        unawaited(
          _controller!.loadHtmlString(_buildHtml(), baseUrl: emailBaseUrl),
        );
      }
    }
  }

  String _buildHtml() => buildEmailHtml(
        widget.htmlBody,
        loadRemoteImages: widget.loadRemoteImages,
      );

  Future<void> _onPageFinished(String url) async {
    // A new document has no selection; the listener is per document.
    if (_selecting && mounted) setState(() => _selecting = false);
    try {
      await _controller!.runJavaScript(emailSelectionListenerJs);
    } catch (_) {
      // WebView gone; nothing to watch.
    }
    await _measureHeight(url);
  }

  Future<void> _measureHeight(String _) async {
    try {
      final result = await _controller!.runJavaScriptReturningResult(
        'document.documentElement.scrollHeight',
      );
      final h = double.tryParse(result.toString());
      if (h != null && h > 0 && mounted) {
        setState(() => _height = clampEmailHeight(h));
      }
    } catch (_) {
      // WebView not ready yet; height stays at default
    }
  }

  NavigationDecision _handleNavigation(NavigationRequest req) {
    final url = req.url;
    if (url == 'about:blank' || url.startsWith('data:')) {
      return NavigationDecision.navigate;
    }
    if (isMailtoUrl(url)) {
      if (mounted) unawaited(openMailtoInApp(context, url));
      return NavigationDecision.prevent;
    }
    unawaited(_showLinkDialog(url));
    return NavigationDecision.prevent;
  }

  Future<void> _showLinkDialog(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null || !mounted) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Open link?'),
        content: SingleChildScrollView(
          child: Text.rich(
            TextSpan(
              style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
              children: buildLinkDialogSpans(url, uri),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Open in browser'),
          ),
        ],
      ),
    );

    if (confirmed == true && mounted) {
      final launched = await launchUrl(
        uri,
        mode: LaunchMode.externalApplication,
      );
      if (!launched && mounted) {
        context.showAppSnackBar(
          'Could not open: $url',
          level: AppLogLevel.warn,
          event: 'webview.open_url_failed',
          data: {'url': url},
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // Linux has no webview_flutter platform implementation — show plain text.
    if (Platform.isLinux) {
      return SelectableText(
        htmlToPlain(widget.htmlBody),
        style: Theme.of(context).textTheme.bodyMedium,
      );
    }
    return SizedBox(
      height: _height,
      child: WebViewWidget.fromPlatformCreationParams(
        params: emailWebViewWidgetCreationParams(
          _controller!.platform,
          platform: defaultTargetPlatform,
          selecting: _selecting,
        ),
      ),
    );
  }
}

/// Upper bound for the email WebView height in logical pixels.
///
/// The WebView is sized to the document's `scrollHeight`, which a hostile or
/// broken mail can make arbitrarily large (e.g. `<div style="height:1e9px">`).
/// Even with Hybrid Composition the native view's physical height must fit an
/// Android `MeasureSpec`, and huge extents make the surrounding ListView
/// unusable. Real newsletters stay far below this; anything taller is cut off
/// and remains readable in full via the plain-text "Select text" view.
@visibleForTesting
const double maxEmailWebViewHeight = 50000;

/// Clamps a measured document height to `1..maxEmailWebViewHeight`.
@visibleForTesting
double clampEmailHeight(double h) =>
    h.clamp(1, maxEmailWebViewHeight).toDouble();

/// Creation params for the email [WebViewWidget].
///
/// The WebView is sized to the full document height (see `_measureHeight`)
/// so the surrounding detail screen scrolls the whole mail. Android's default
/// platform-view modes (Texture Layer, or its Virtual Display fallback) render
/// the WebView into a buffer of that full size; a long newsletter at a high
/// pixel ratio exceeds the GPU's maximum texture size (e.g. ~10k logical px *
/// 2.8 > 16384 px) and the body renders as a blank, dark area (issue #1212).
/// Hybrid Composition embeds the native WebView in the view hierarchy instead,
/// where Chromium only draws the visible tiles, so tall mails render (up to
/// [maxEmailWebViewHeight]).
///
/// Trade-off: on Android 9 and older Hybrid Composition copies Flutter frames
/// through memory while the WebView is on screen, so scrolling a mail can be
/// less smooth there. Rendering the body at all outweighs that. Host tests
/// cover only these params; the rendering itself needs a device check.
@visibleForTesting
PlatformWebViewWidgetCreationParams emailWebViewWidgetCreationParams(
  PlatformWebViewController controller, {
  required TargetPlatform platform,
  bool selecting = false,
}) {
  final gestureRecognizers =
      emailWebViewGestureRecognizers(selecting: selecting);
  if (platform == TargetPlatform.android) {
    return AndroidWebViewWidgetCreationParams(
      controller: controller,
      gestureRecognizers: gestureRecognizers,
      displayWithHybridComposition: true,
    );
  }
  return PlatformWebViewWidgetCreationParams(
    controller: controller,
    gestureRecognizers: gestureRecognizers,
  );
}

/// Name of the JavaScript channel the mail document reports its text
/// selection on: `"1"` when text is selected, `"0"` when not.
@visibleForTesting
const String emailSelectionChannel = 'SharedInboxSelection';

/// Run after each page load (page scripts are blocked by the CSP, scripts of
/// the app are not): reports on [emailSelectionChannel] whenever the
/// document's selection starts or ends.
@visibleForTesting
const String emailSelectionListenerJs = """
(function () {
  if (window.__sharedInboxSelection) return;
  window.__sharedInboxSelection = true;
  var last = '0';
  document.addEventListener('selectionchange', function () {
    var s = document.getSelection();
    var now = s && !s.isCollapsed ? '1' : '0';
    if (now === last) return;
    last = now;
    $emailSelectionChannel.postMessage(now);
  });
})();
""";

/// Gesture recognizers registered on the email [WebViewWidget].
///
/// Without a long-press recognizer the surrounding scrollable detail screen
/// wins the gesture arena, so the WebView never receives the long-press that
/// starts a text selection and HTML email text cannot be selected (issue
/// #462). Otherwise only the long-press is claimed: vertical drags still
/// scroll the detail screen, horizontal ones still swipe to the next mail.
///
/// While text is [selecting] the WebView claims every gesture: dragging a
/// selection handle is a drag, which the scroll view or the swipe would
/// otherwise win, cancelling it in the WebView, so a selection could not be
/// extended or moved (#1475). A tap that clears the selection hands the
/// gestures back.
@visibleForTesting
Set<Factory<OneSequenceGestureRecognizer>> emailWebViewGestureRecognizers({
  bool selecting = false,
}) {
  if (selecting) {
    return const {
      Factory<OneSequenceGestureRecognizer>(EagerGestureRecognizer.new),
    };
  }
  return const {
    Factory<OneSequenceGestureRecognizer>(LongPressGestureRecognizer.new),
  };
}

/// Whether [url] begins with the `mailto:` scheme. Case-insensitive, matching
/// the scheme-comparison rules from RFC 3986 §3.1.
bool isMailtoUrl(String url) => url.toLowerCase().startsWith('mailto:');

/// Routes a `mailto:` link to the in-app compose screen (via `/compose`)
/// instead of handing it off to another mail app.
///
/// Falls back to launching the URI externally when [url] cannot be parsed as
/// a `mailto:` URI — a defensive path that should not normally be reached
/// because callers gate on [isMailtoUrl] first.
Future<void> openMailtoInApp(BuildContext context, String url) async {
  final uri = Uri.tryParse(url);
  final fields = uri == null ? null : parseMailto(uri);
  if (fields == null) {
    if (uri != null) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
    return;
  }
  unawaited(
    context.push(
      '/compose',
      extra: <String, dynamic>{
        if (fields.to != null) 'prefillTo': fields.to,
        if (fields.cc != null) 'prefillCc': fields.cc,
        if (fields.bcc != null) 'prefillBcc': fields.bcc,
        if (fields.subject != null) 'prefillSubject': fields.subject,
        if (fields.body != null) 'prefillBody': fields.body,
      },
    ),
  );
}

/// Splits [url] into text spans so the registered domain (last two DNS labels
/// of [uri]'s host) can be rendered in bold to aid phishing detection.
///
/// Returns the URL as a single plain span when [uri] has no host or the host
/// cannot be located in the URL string.
@visibleForTesting
List<TextSpan> buildLinkDialogSpans(String url, Uri uri) {
  final host = uri.host;
  if (host.isEmpty) return [TextSpan(text: url)];

  final hostStart = url.toLowerCase().indexOf(host.toLowerCase());
  if (hostStart < 0) return [TextSpan(text: url)];

  final parts = host.split('.');
  final registeredLen = parts.length >= 2
      ? parts.last.length + 1 + parts[parts.length - 2].length
      : host.length;

  final domainStart = hostStart + host.length - registeredLen;
  final domainEnd = hostStart + host.length;

  return [
    TextSpan(text: url.substring(0, domainStart)),
    TextSpan(
      text: url.substring(domainStart, domainEnd),
      style: const TextStyle(fontWeight: FontWeight.bold),
    ),
    TextSpan(text: url.substring(domainEnd)),
  ];
}
