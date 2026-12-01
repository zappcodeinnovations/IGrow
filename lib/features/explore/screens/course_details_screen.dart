import 'dart:io';

import 'package:chewie/chewie.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import 'package:video_player/video_player.dart';

import '../../../core/localization/app_strings.dart';
import '../../../core/network/api_exception.dart';
import '../../../core/router/app_router.dart';
import '../../../core/router/route_names.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/utils/app_toast.dart';
import '../../../core/widgets/app_error_state.dart';
import '../../../data/models/api_models/course_models.dart';
import '../../../data/models/api_models/wishlist_model.dart';
import '../../../data/models/user_role.dart';
import '../../auth/providers/auth_provider.dart';
import '../../auth/widgets/complete_social_profile_dialog.dart';
import '../../auth/widgets/require_login_dialog.dart';
import '../../cart/providers/cart_provider.dart';
import '../../home_farmer/providers/student_provider.dart';
import '../../wishlist/providers/wishlist_provider.dart';
import '../providers/explore_provider.dart';
import '../widgets/course_review_modal.dart';
import 'course_player_screen.dart' show resolveQualityStreamUrl;

/// Agrilearn Live Course View (Public Landing & Details Screen)
/// Matches Agrilearn website layout:
/// - Deep green canopy Hero Header with category, title, metrics, instructor
/// - Responsive Floating / Sidebar Purchase Card with video preview overlay
/// - "What you'll learn" card with checkmarks
/// - "Course Content" accordion with section & lecture preview playback
/// - "Description" & "Student Feedback"
/// - Role-based guard: only students can purchase/enroll in courses
class CourseDetailsScreen extends ConsumerStatefulWidget {
  const CourseDetailsScreen({super.key, required this.courseId});

  final String courseId;

  /// Resolves raw course video URLs (including Bunny iframe embed/play pages) to direct streamable URLs.
  static Future<
    ({String primaryUrl, String? fallbackUrl, Map<String, String> headers})
  >
  resolveVideoStream(
    String rawUrl, {
    String? bunnyId,
    String? authToken,
  }) async {
    const defaultHeaders = {
      'Referer': 'https://iframe.mediadelivery.net/',
      'User-Agent':
          'Mozilla/5.0 (Linux; Android 10; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36',
    };

    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) {
      return (primaryUrl: '', fallbackUrl: null, headers: <String, String>{});
    }

    // Ensure relative paths from Django (/media/...) are normalized to full HTTP URLs with encoding
    String normalizedUrl = trimmed;
    if (!normalizedUrl.startsWith('http://') &&
        !normalizedUrl.startsWith('https://')) {
      final clean = normalizedUrl.startsWith('/')
          ? normalizedUrl
          : '/$normalizedUrl';
      normalizedUrl = 'https://iagrow.zappcode.in$clean';
    }
    // Safely encode URL without double-encoding already percent-encoded UTF-8 components (e.g. Marathi chars)
    try {
      normalizedUrl = Uri.encodeFull(Uri.decodeFull(normalizedUrl));
    } catch (_) {
      normalizedUrl = Uri.encodeFull(normalizedUrl);
    }

    // 1. Direct media files (e.g. uploaded .mp4 or Django media) that are not embed pages
    final isEmbed =
        normalizedUrl.contains('mediadelivery.net') ||
        normalizedUrl.contains('/play/') ||
        normalizedUrl.contains('/embed/');

    if (!isEmbed &&
        (normalizedUrl.toLowerCase().contains('.mp4') ||
            normalizedUrl.toLowerCase().contains('/media/') ||
            normalizedUrl.toLowerCase().contains('.mov') ||
            normalizedUrl.toLowerCase().contains('.m4v'))) {
      final Map<String, String> standardHeaders = {};
      if (normalizedUrl.contains('iagrow.zappcode.in') && authToken != null) {
        standardHeaders['Authorization'] = 'Bearer $authToken';
      }
      return (
        primaryUrl: normalizedUrl,
        fallbackUrl: null,
        headers: standardHeaders,
      );
    }

    // 2. If URL is a Bunny iframe embed or mediadelivery link, scrape/resolve the direct stream
    if (isEmbed) {
      try {
        final res = await http
            .get(
              Uri.parse(normalizedUrl),
              headers: {
                'Referer': 'https://iagrow.zappcode.in/',
                'User-Agent':
                    'Mozilla/5.0 (Linux; Android 10; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36',
              },
            )
            .timeout(const Duration(seconds: 4));

        if (res.statusCode >= 200 && res.statusCode < 300) {
          final mp4Match =
              RegExp(
                r'<meta[^>]+content="([^"]+\.mp4)"[^>]+property="og:video:url"',
              ).firstMatch(res.body) ??
              RegExp(
                r'<meta[^>]+property="og:video:url"[^>]+content="([^"]+\.mp4)"',
              ).firstMatch(res.body) ??
              RegExp(r'content="([^"]+\.mp4)"').firstMatch(res.body);
          final m3u8Match =
              RegExp(
                r'content-src="([^"]+playlist\.m3u8)"',
              ).firstMatch(res.body) ??
              RegExp(r'"([^"]+playlist\.m3u8)"').firstMatch(res.body);

          String? mp4Url = mp4Match?.group(1);
          String? m3u8Url = m3u8Match?.group(1);

          if (m3u8Url == null && mp4Url != null && mp4Url.contains('/play_')) {
            m3u8Url = mp4Url.replaceFirst(
              RegExp(r'/play_[^\.]+\.mp4'),
              '/playlist.m3u8',
            );
          }

          if (m3u8Url != null) {
            return (
              primaryUrl: m3u8Url,
              fallbackUrl: mp4Url,
              headers: defaultHeaders,
            );
          } else if (mp4Url != null) {
            return (
              primaryUrl: mp4Url,
              fallbackUrl: null,
              headers: defaultHeaders,
            );
          }
        }
      } catch (e) {
        debugPrint('⚠️ [CourseDetails] Could not scrape embed page: $e');
      }

      // Regex fallback if scraping timed out
      final playMatch = RegExp(
        r'/(?:play|embed)/(\d+)/([0-9a-fA-F\-]+)',
      ).firstMatch(normalizedUrl);
      final effectiveId = bunnyId ?? playMatch?.group(2);
      if (playMatch != null && effectiveId != null) {
        final libId = playMatch.group(1);
        final inferredM3u8 =
            'https://vz-$libId.b-cdn.net/$effectiveId/playlist.m3u8';
        final fallbackM3u8 =
            'https://vz-716870.b-cdn.net/$effectiveId/playlist.m3u8';
        return (
          primaryUrl: inferredM3u8,
          fallbackUrl: fallbackM3u8,
          headers: defaultHeaders,
        );
      }
    }

    // 3. Direct Bunny CDN URLs
    if (normalizedUrl.contains('b-cdn.net')) {
      return (
        primaryUrl: normalizedUrl,
        fallbackUrl: null,
        headers: defaultHeaders,
      );
    }

    // 4. Fallback for deprecated Google Cloud Storage sample link
    if (normalizedUrl.contains('commondatastorage.googleapis.com') &&
        normalizedUrl.contains('BigBuckBunny.mp4')) {
      return (
        primaryUrl:
            'https://test-videos.co.uk/vids/bigbuckbunny/mp4/h264/720/Big_Buck_Bunny_720_10s_1MB.mp4',
        fallbackUrl: null,
        headers: <String, String>{},
      );
    }

    // 5. Standard Direct or backend server URLs
    final Map<String, String> standardHeaders = {};
    if (normalizedUrl.contains('iagrow.zappcode.in') && authToken != null) {
      standardHeaders['Authorization'] = 'Bearer $authToken';
    }

    return (
      primaryUrl: normalizedUrl,
      fallbackUrl: null,
      headers: standardHeaders,
    );
  }

  @override
  ConsumerState<CourseDetailsScreen> createState() =>
      _CourseDetailsScreenState();
}

class _CourseDetailsScreenState extends ConsumerState<CourseDetailsScreen>
    with WidgetsBindingObserver, RouteAware {
  VideoPlayerController? _videoPlayerController;
  ChewieController? _chewieController;
  String? _activeVideoUrl;
  bool _isPlayingVideo = false;
  bool _isLoadingVideo = false;
  bool _mainPreviewLimitReached = false;
  bool _isMainReplaying = false;
  Duration? _activePreviewLimit;
  bool _isAddingToCart = false;
  bool _isEnrollingFree = false;
  bool _isTogglingWishlist = false;
  String _selectedQuality = 'Auto';
  String? _activeBaseStreamUrl;

  // Track expanded state for sections
  final Map<String, bool> _sectionExpanded = {};

  final GlobalKey _videoPreviewKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final modalRoute = ModalRoute.of(context);
    if (modalRoute != null) {
      appRouteObserver.subscribe(this, modalRoute);
    }
  }

  @override
  void didPushNext() {
    // When navigating to Cart, Wishlist, Player or other screens, pause preview playback
    _pauseVideoPlayback();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached) {
      _pauseVideoPlayback();
    }
  }

  void _pauseVideoPlayback() {
    if (_videoPlayerController != null &&
        _videoPlayerController!.value.isPlaying) {
      _videoPlayerController!.pause();
      if (mounted) {
        setState(() => _isPlayingVideo = false);
      }
    }
  }

  void _checkVideoVisibilityOnScroll() {
    if (_videoPlayerController == null ||
        !_videoPlayerController!.value.isPlaying) {
      return;
    }
    final renderBox =
        _videoPreviewKey.currentContext?.findRenderObject() as RenderBox?;
    if (renderBox != null && renderBox.hasSize && renderBox.attached) {
      final position = renderBox.localToGlobal(Offset.zero);
      final height = renderBox.size.height;
      // If the bottom of the video player has scrolled above the visible viewport (e.g. past the top AppBar),
      // or if it scrolled completely below the screen, pause playback.
      if (position.dy + height <= 0 ||
          position.dy >= MediaQuery.of(context).size.height) {
        _pauseVideoPlayback();
      }
    }
  }

  @override
  void dispose() {
    appRouteObserver.unsubscribe(this);
    WidgetsBinding.instance.removeObserver(this);
    _videoPlayerController?.removeListener(_onMainVideoPlayerTick);
    _videoPlayerController?.pause();
    _chewieController?.dispose();
    _videoPlayerController?.dispose();
    super.dispose();
  }

  String _formatCourseDuration(ApiCourseDetail course) {
    int totalLectureSeconds = 0;
    bool hasLectureDuration = false;

    for (final section in course.sections) {
      for (final lecture in section.lectures) {
        int lectureSec = 0;
        if (lecture.duration != null && lecture.duration! > 0) {
          lectureSec = lecture.duration!;
        } else if (lecture.durationFormatted != null &&
            lecture.durationFormatted!.trim().isNotEmpty) {
          final clean = lecture.durationFormatted!.trim();
          final parts = clean.split(':');
          if (parts.length == 2) {
            final m = int.tryParse(parts[0]) ?? 0;
            final s = int.tryParse(parts[1]) ?? 0;
            lectureSec = (m * 60) + s;
          } else if (parts.length == 3) {
            final h = int.tryParse(parts[0]) ?? 0;
            final m = int.tryParse(parts[1]) ?? 0;
            final s = int.tryParse(parts[2]) ?? 0;
            lectureSec = (h * 3600) + (m * 60) + s;
          }
        }
        if (lectureSec > 0) {
          totalLectureSeconds += lectureSec;
          hasLectureDuration = true;
        }
      }
    }

    if (hasLectureDuration && totalLectureSeconds > 0) {
      if (totalLectureSeconds < 60) {
        return '$totalLectureSeconds secs';
      }
      final totalMinutes = (totalLectureSeconds / 60).round();
      if (totalMinutes < 60) {
        final displayMin = totalMinutes <= 0 ? 1 : totalMinutes;
        return '$displayMin min${displayMin == 1 ? '' : 's'}';
      }
      final hours = totalMinutes ~/ 60;
      final remainingMinutes = totalMinutes % 60;
      if (remainingMinutes == 0) {
        return '$hours ${hours == 1 ? "hr" : "hrs"}';
      }
      return '$hours hr $remainingMinutes mins';
    }

    // Fall back to parsed course.totalDuration if lectures don't have duration info
    final totalDuration = course.totalDuration;
    if (totalDuration == null || totalDuration.trim().isEmpty) return '0 mins';
    final parsed =
        double.tryParse(totalDuration.replaceAll(RegExp(r'[^0-9.]'), '')) ??
        0.0;
    final totalMinutes = parsed.round();
    if (totalMinutes <= 0) return '0 mins';
    if (totalMinutes < 60) {
      return '$totalMinutes mins';
    }
    final hours = totalMinutes ~/ 60;
    final remainingMinutes = totalMinutes % 60;
    if (remainingMinutes == 0) {
      return '$hours ${hours == 1 ? "hr" : "hrs"}';
    }
    return '$hours hr $remainingMinutes mins';
  }

  void _onMainVideoPlayerTick() {
    if (_videoPlayerController == null ||
        !_videoPlayerController!.value.isInitialized)
      return;
    if (_isMainReplaying) return;
    final limit = _activePreviewLimit;
    if (limit == null) return;
    final currentPos = _videoPlayerController!.value.position;
    final totalDuration = _videoPlayerController!.value.duration;

    if (totalDuration > limit && currentPos >= limit) {
      if (_videoPlayerController!.value.isPlaying) {
        _videoPlayerController!.pause();
      }
      if (!_mainPreviewLimitReached) {
        _videoPlayerController!.seekTo(limit);
        if (_chewieController != null && _chewieController!.isFullScreen) {
          _chewieController!.exitFullScreen();
        }
        if (mounted) {
          setState(() {
            _mainPreviewLimitReached = true;
          });
        }
      }
    } else if (_mainPreviewLimitReached && currentPos < limit) {
      if (mounted) {
        setState(() {
          _mainPreviewLimitReached = false;
        });
      }
    }
  }

  Future<void> _replayMainSample() async {
    if (_videoPlayerController == null) return;
    _isMainReplaying = true;
    setState(() => _mainPreviewLimitReached = false);
    try {
      await _videoPlayerController!.pause();
      await _videoPlayerController!.seekTo(Duration.zero);
      await _videoPlayerController!.play();
    } catch (e) {
      debugPrint('⚠️ [MainPreview] Replay failed: ');
    } finally {
      _isMainReplaying = false;
    }
  }

  Future<void> _initializePlayer(
    String videoUrl, {
    bool autoPlay = false,
    String? bunnyId,
    Duration? previewLimit,
  }) async {
    _activePreviewLimit = previewLimit;
    _mainPreviewLimitReached = false;
    if (_activeVideoUrl == videoUrl && _videoPlayerController != null) {
      if (autoPlay && !_videoPlayerController!.value.isPlaying) {
        _videoPlayerController!.play();
        setState(() => _isPlayingVideo = true);
      }
      return;
    }

    _activeVideoUrl = videoUrl;
    setState(() {
      _isLoadingVideo = true;
      _isPlayingVideo = true;
    });

    final oldChewie = _chewieController;
    final oldPlayer = _videoPlayerController;
    oldPlayer?.removeListener(_onMainVideoPlayerTick);
    _chewieController = null;
    _videoPlayerController = null;
    oldChewie?.dispose();
    oldPlayer?.dispose();

    try {
      if (videoUrl.startsWith('http')) {
        final token = await ref.read(tokenStorageProvider).getAccessToken();
        final resolved = await CourseDetailsScreen.resolveVideoStream(
          videoUrl,
          bunnyId: bunnyId,
          authToken: token,
        );
        _activeBaseStreamUrl = resolved.primaryUrl;
        final effectiveUrl = resolveQualityStreamUrl(
          resolved.primaryUrl,
          _selectedQuality,
        );

        bool initialized = false;

        // Attempt 1: Primary Stream URL with headers
        try {
          _videoPlayerController = VideoPlayerController.networkUrl(
            Uri.parse(effectiveUrl),
            httpHeaders: resolved.headers,
          );
          await _videoPlayerController!.initialize().timeout(
            const Duration(seconds: 10),
          );
          initialized = true;
        } catch (e1) {
          debugPrint(
            '⚠️ [CourseDetails] Primary video init failed ($e1). Trying fallback...',
          );
        }

        // Attempt 2: Fallback MP4 URL if primary HLS failed
        if (!initialized &&
            resolved.fallbackUrl != null &&
            resolved.fallbackUrl != resolved.primaryUrl) {
          await _videoPlayerController?.dispose();
          try {
            _videoPlayerController = VideoPlayerController.networkUrl(
              Uri.parse(resolved.fallbackUrl!),
              httpHeaders: resolved.headers,
            );
            await _videoPlayerController!.initialize().timeout(
              const Duration(seconds: 10),
            );
            initialized = true;
          } catch (e2) {
            debugPrint('⚠️ [CourseDetails] Fallback video init failed: $e2');
          }
        }

        // Attempt 3: No-headers retry if 401/403 occurred with headers
        if (!initialized) {
          await _videoPlayerController?.dispose();
          try {
            _videoPlayerController = VideoPlayerController.networkUrl(
              Uri.parse(resolved.primaryUrl),
            );
            await _videoPlayerController!.initialize().timeout(
              const Duration(seconds: 10),
            );
            initialized = true;
          } catch (e3) {
            debugPrint('⚠️ [CourseDetails] No-header video init failed: $e3');
          }
        }

        if (!initialized) {
          throw Exception('Failed to load video stream on all attempts.');
        }
      } else {
        _videoPlayerController = VideoPlayerController.file(File(videoUrl));
        await _videoPlayerController!.initialize();
      }

      if (!mounted) return;

      _videoPlayerController!.addListener(_onMainVideoPlayerTick);

      _chewieController = ChewieController(
        videoPlayerController: _videoPlayerController!,
        autoPlay: autoPlay,
        looping: false,
        allowFullScreen: true,
        allowMuting: true,
        showControls: true,
        showOptions: true,
        additionalOptions: (context) {
          if (_activeBaseStreamUrl == null ||
              !_activeBaseStreamUrl!.startsWith('http')) {
            return [];
          }
          return [
            OptionItem(
              onTap: (ctx) {
                Navigator.of(ctx).pop();
                _showMainQualitySelectionSheet(context);
              },
              iconData: Icons.tune_rounded,
              title: 'Quality',
              subtitle: _selectedQuality,
            ),
          ];
        },
        materialProgressColors: ChewieProgressColors(
          playedColor: AppColors.primaryGreen,
          handleColor: AppColors.primaryGreen,
          backgroundColor: AppColors.lineLight,
          bufferedColor: AppColors.canopyStart,
        ),
        placeholder: Container(
          color: Colors.black,
          child: const Center(
            child: CircularProgressIndicator(color: AppColors.primaryGreen),
          ),
        ),
        errorBuilder: (context, errorMessage) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.error_outline,
                    color: Colors.white,
                    size: 32,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Preview stream error: $errorMessage',
                    style: const TextStyle(color: Colors.white70, fontSize: 12),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
          );
        },
      );

      setState(() {
        _isLoadingVideo = false;
        _isPlayingVideo = true;
      });
    } catch (e) {
      debugPrint('❌ [COURSE DETAILS] Error initializing video player: $e');
      if (mounted) {
        setState(() {
          _isLoadingVideo = false;
          _isPlayingVideo = false;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Row(
              children: [
                Icon(Icons.error_outline, color: Colors.white, size: 20),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Unable to play preview video. Please try again.',
                  ),
                ),
              ],
            ),
            backgroundColor: Colors.red.shade700,
            duration: const Duration(seconds: 3),
          ),
        );
      }
    }
  }

  void _showMainQualitySelectionSheet(BuildContext sheetContext) {
    final isDark = Theme.of(sheetContext).brightness == Brightness.dark;

    final qualities = [
      {
        'value': 'Auto',
        'title': 'Auto (Recommended)',
        'desc': 'Adjusts resolution dynamically based on network',
        'icon': Icons.auto_awesome_rounded,
      },
      {
        'value': '480p',
        'title': '480p (High)',
        'desc': 'Clear picture quality, best on Wi-Fi',
        'icon': Icons.hd_outlined,
      },
      {
        'value': '360p',
        'title': '360p (Standard)',
        'desc': 'Balanced video quality & data usage',
        'icon': Icons.smart_display_outlined,
      },
      {
        'value': '240p',
        'title': '240p (Data Saver)',
        'desc': 'Lowest data usage, suitable for weak cellular',
        'icon': Icons.data_saver_on_outlined,
      },
    ];

    showModalBottomSheet(
      context: sheetContext,
      useRootNavigator: true,
      backgroundColor: isDark ? AppColors.cardDark : AppColors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Row(
                      children: [
                        const Icon(
                          Icons.tune_rounded,
                          color: AppColors.primaryGreen,
                          size: 22,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          'Video Playback Quality',
                          style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                    IconButton(
                      icon: const Icon(Icons.close_rounded, size: 20),
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                ...qualities.map((item) {
                  final value = item['value'] as String;
                  final isSelected = _selectedQuality == value;
                  return InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () {
                      Navigator.pop(ctx);
                      if (!isSelected) {
                        _changeMainVideoQuality(value);
                      }
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        vertical: 12,
                        horizontal: 12,
                      ),
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      decoration: BoxDecoration(
                        color: isSelected
                            ? AppColors.primaryGreen.withValues(alpha: 0.1)
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(12),
                        border: isSelected
                            ? Border.all(
                                color: AppColors.primaryGreen.withValues(
                                  alpha: 0.3,
                                ),
                              )
                            : null,
                      ),
                      child: Row(
                        children: [
                          Icon(
                            item['icon'] as IconData,
                            size: 20,
                            color: isSelected
                                ? AppColors.primaryGreen
                                : AppColors.inkSoft,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  item['title'] as String,
                                  style: Theme.of(ctx).textTheme.bodyMedium
                                      ?.copyWith(
                                        fontWeight: isSelected
                                            ? FontWeight.bold
                                            : FontWeight.w500,
                                        color: isSelected
                                            ? AppColors.primaryGreen
                                            : null,
                                      ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  item['desc'] as String,
                                  style: Theme.of(ctx).textTheme.bodySmall
                                      ?.copyWith(
                                        color: isDark
                                            ? Colors.white60
                                            : AppColors.inkSoft,
                                      ),
                                ),
                              ],
                            ),
                          ),
                          if (isSelected)
                            const Icon(
                              Icons.check_circle_rounded,
                              color: AppColors.primaryGreen,
                              size: 20,
                            ),
                        ],
                      ),
                    ),
                  );
                }),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _changeMainVideoQuality(String newQuality) async {
    if (_videoPlayerController == null || _activeBaseStreamUrl == null) return;
    final previousQuality = _selectedQuality;
    final currentPosition = _videoPlayerController!.value.position;
    final wasPlaying = _videoPlayerController!.value.isPlaying;

    setState(() {
      _selectedQuality = newQuality;
      _isLoadingVideo = true;
    });

    try {
      final targetUrl = resolveQualityStreamUrl(
        _activeBaseStreamUrl!,
        newQuality,
      );
      final token = await ref.read(tokenStorageProvider).getAccessToken();
      final isBunny =
          targetUrl.contains('b-cdn.net') ||
          targetUrl.contains('bunny') ||
          targetUrl.contains('mediadelivery.net');
      Map<String, String> headers = {};
      final isBackendHost =
          targetUrl.contains('iagrow.zappcode.in') ||
          targetUrl.contains('localhost') ||
          targetUrl.contains('127.0.0.1') ||
          targetUrl.contains('10.0.2.2');
      if (token != null && isBackendHost) {
        headers['Authorization'] = 'Bearer $token';
      }
      if (isBunny) {
        headers['Referer'] = 'https://iframe.mediadelivery.net/';
        headers['User-Agent'] =
            'Mozilla/5.0 (Linux; Android 10; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';
      }

      VideoPlayerController newController = VideoPlayerController.networkUrl(
        Uri.parse(targetUrl),
        httpHeaders: headers,
      );

      try {
        await newController.initialize().timeout(
          const Duration(seconds: 12),
          onTimeout: () => throw Exception('Quality switch timed out'),
        );
      } catch (err) {
        debugPrint(
          '⚠️ [CourseDetails] Quality stream failed with headers, retrying without: $err',
        );
        await newController.dispose();
        newController = VideoPlayerController.networkUrl(Uri.parse(targetUrl));
        await newController.initialize().timeout(
          const Duration(seconds: 12),
          onTimeout: () => throw Exception('Quality switch timed out on retry'),
        );
      }

      _videoPlayerController?.removeListener(_onMainVideoPlayerTick);
      final oldPlayer = _videoPlayerController;
      final oldChewie = _chewieController;

      _videoPlayerController = newController;
      if (currentPosition > Duration.zero) {
        await _videoPlayerController!.seekTo(currentPosition);
      }
      _videoPlayerController!.addListener(_onMainVideoPlayerTick);

      _chewieController = ChewieController(
        videoPlayerController: _videoPlayerController!,
        autoPlay: wasPlaying,
        looping: false,
        allowFullScreen: true,
        allowMuting: true,
        showControls: true,
        showOptions: true,
        additionalOptions: (context) {
          return [
            OptionItem(
              onTap: (ctx) {
                Navigator.of(ctx).pop();
                _showMainQualitySelectionSheet(context);
              },
              iconData: Icons.tune_rounded,
              title: 'Quality',
              subtitle: _selectedQuality,
            ),
          ];
        },
        materialProgressColors: ChewieProgressColors(
          playedColor: AppColors.primaryGreen,
          handleColor: AppColors.primaryGreen,
          backgroundColor: AppColors.lineLight,
          bufferedColor: AppColors.canopyStart,
        ),
      );

      oldChewie?.dispose();
      await oldPlayer?.dispose();

      if (wasPlaying) {
        await _videoPlayerController!.play();
      }

      if (mounted) {
        setState(() {
          _isLoadingVideo = false;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Video quality changed to $newQuality'),
            duration: const Duration(seconds: 2),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      debugPrint('❌ [CourseDetails] Failed to change video quality: $e');
      if (mounted) {
        setState(() {
          _selectedQuality = previousQuality;
          _isLoadingVideo = false;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Could not switch quality ($e)'),
            backgroundColor: AppColors.error,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  void _openFreePreviewModal({
    required BuildContext context,
    required ApiCourseDetail course,
    required ApiLecture lecture,
  }) async {
    final token = await ref.read(tokenStorageProvider).getAccessToken();
    if (!context.mounted) return;

    if (_videoPlayerController != null &&
        _videoPlayerController!.value.isPlaying) {
      _videoPlayerController!.pause();
    }

    final user = ref.read(authProvider).user;
    final isInstructor = user?.isInstructor == true || user?.isAdmin == true;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (modalCtx) => _FreePreviewModalSheet(
        course: course,
        lecture: lecture,
        token: token,
        showEnrollButton: !isInstructor,
        onEnroll: () {
          Navigator.pop(modalCtx);
          final rawPrice = course.price ?? '0.00';
          final parsedPrice = double.tryParse(rawPrice) ?? 0.0;
          if (parsedPrice == 0) {
            _handleEnrollFree(context, course);
          } else {
            _handleBuyNow(context, course);
          }
        },
      ),
    );
  }

  // ── Role Guard: Student-Only Purchase ─────────────────────────────────────

  void _showStudentOnlyDialog(BuildContext context) {
    final user = ref.read(authProvider).user;
    final canSwitchToFarmer =
        user != null && user.grantedRoles.contains(UserRole.farmer);

    showDialog(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        icon: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: AppColors.warning.withValues(alpha: 0.15),
            shape: BoxShape.circle,
          ),
          child: const Icon(
            Icons.school_outlined,
            color: AppColors.warning,
            size: 32,
          ),
        ),
        title: const Text(
          'Student Only Action',
          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
          textAlign: TextAlign.center,
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'This action is only available to students and farmers.\n\nInstructors cannot purchase courses. Please switch to your Student / Farmer profile to enroll.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13.5, height: 1.4),
            ),
            if (canSwitchToFarmer) ...[
              const SizedBox(height: 14),
              const Text(
                'A Student profile is available on your account. Would you like to switch?',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: Colors.grey),
              ),
            ],
          ],
        ),
        actionsAlignment: MainAxisAlignment.center,
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx),
            child: const Text('OK'),
          ),
          /*
          if (canSwitchToFarmer)
            FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: AppColors.primaryGreen,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
              icon: const Icon(Icons.swap_horiz, size: 18),
              label: const Text('Switch to Student'),
              onPressed: () async {
                Navigator.pop(dialogCtx);
                try {
                  await ref.read(authProvider.notifier).switchRole(UserRole.farmer);
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Switched to Student / Farmer mode! Now you can enroll.'),
                        backgroundColor: AppColors.primaryGreen,
                      ),
                    );
                  }
                } catch (e) {
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('Failed to switch role: $e'), backgroundColor: AppColors.error),
                    );
                  }
                }
              },
            ),
          */
        ],
      ),
    );
  }

  Future<void> _handleAddToCart(
    BuildContext context,
    ApiCourseDetail course,
  ) async {
    // 1. If not authenticated, prompt in-app login/OTP popup first
    final authState = ref.read(authProvider);
    if (!authState.isAuthenticated) {
      final loggedIn = await RequireLoginDialog.show(context);
      if (!loggedIn || !ref.read(authProvider).isAuthenticated) return;
    }

    final user = ref.read(authProvider).user;
    if (user != null && user.activeRole != UserRole.farmer) {
      _showStudentOnlyDialog(context);
      return;
    }

    setState(() => _isAddingToCart = true);
    // Always use course.id (UUID from API) — widget.courseId may be a slug
    final effectiveCourseId = course.id.isNotEmpty
        ? course.id
        : widget.courseId;
    debugPrint(
      '🛒 [CourseDetails] Adding course to cart: ${course.title} (widgetId: ${widget.courseId}, courseId: $effectiveCourseId)',
    );

    try {
      await ref.read(cartProvider.notifier).addToCart(effectiveCourseId);
      debugPrint(
        '✅ [CourseDetails] Added course to cart SUCCESS: ${course.title}',
      );
      if (context.mounted) {
        final messenger = ScaffoldMessenger.of(context);
        messenger.clearSnackBars();
        messenger.showSnackBar(
          const SnackBar(
            content: Text('Added to cart! 🛒'),
            duration: Duration(milliseconds: 2000),
            backgroundColor: AppColors.primaryGreen,
          ),
        );
      }
    } catch (e) {
      debugPrint('❌ [CourseDetails] Add to cart ERROR: $e');
      String errMsg = '';
      if (e is ApiException) {
        errMsg = e.message;
      } else {
        errMsg = e
            .toString()
            .replaceAll('Exception: ', '')
            .replaceAll('ClientException: ', '')
            .trim();
      }

      final lower = errMsg.toLowerCase();
      if (context.mounted) {
        final messenger = ScaffoldMessenger.of(context);
        messenger.clearSnackBars();

        if (lower.contains('already enrolled') ||
            lower.contains('already purchased')) {
          ref.invalidate(studentEnrollmentsProvider);
          messenger.showSnackBar(
            const SnackBar(
              content: Text(
                'You are already enrolled in this course! Tap Start Learning to begin. 🎓',
              ),
              backgroundColor: AppColors.primaryGreen,
              duration: Duration(seconds: 3),
            ),
          );
        } else if (lower.contains('already in cart') ||
            lower.contains('already added') ||
            lower.contains('item already')) {
          // If already in cart on backend, refresh cart provider so UI updates to "Go to Cart"
          ref.invalidate(cartProvider);
          AppToast.showWarning(
            context,
            tr(ref, 'Course is already in your cart. 🛒'),
            duration: const Duration(seconds: 3),
            action: SnackBarAction(
              label: tr(ref, 'View Cart'),
              textColor: Colors.white,
              onPressed: () => context.push(RouteNames.cart),
            ),
          );
        } else if (lower.contains('only student') ||
            (lower.contains('student') && lower.contains('buy'))) {
          _showStudentOnlyDialog(context);
        } else {
          // Clean user-friendly message for any network or technical errors
          String displayMsg = errMsg;
          if (lower.contains('abort') ||
              lower.contains('connection') ||
              lower.contains('socket') ||
              lower.contains('network') ||
              lower.contains('failed host lookup') ||
              lower.contains('timeout') ||
              lower.contains('uri=') ||
              lower.contains('http') ||
              lower.contains('errno') ||
              lower.contains('clientsoftware')) {
            displayMsg =
                'Unable to add course to cart. Please check your internet connection.';
          }

          messenger.showSnackBar(
            SnackBar(
              content: Text(displayMsg),
              backgroundColor: AppColors.error,
              duration: const Duration(seconds: 3),
            ),
          );
        }
      }
    } finally {
      if (mounted) {
        setState(() => _isAddingToCart = false);
      }
    }
  }

  Future<void> _handleBuyNow(BuildContext context, ApiCourseDetail course) async {
    // 1. If not authenticated, prompt in-app login/OTP popup first
    final authState = ref.read(authProvider);
    if (!authState.isAuthenticated) {
      final loggedIn = await RequireLoginDialog.show(context);
      if (!loggedIn || !ref.read(authProvider).isAuthenticated) return;
    }

    final user = ref.read(authProvider).user;
    if (user != null && user.activeRole != UserRole.farmer) {
      _showStudentOnlyDialog(context);
      return;
    }

    // Prompt for phone number if missing before checkout
    if (user != null && user.phone.trim().isEmpty) {
      final completed = await CompleteSocialProfileDialog.show(context, user);
      if (!completed) return;
    }

    if (!context.mounted) return;
    // Always use course.id (UUID) for checkout; widget.courseId may be a slug
    final effectiveId = course.id.isNotEmpty ? course.id : widget.courseId;
    context.push('/checkout?courseId=$effectiveId');
  }

  Future<void> _handleEnrollFree(
    BuildContext context,
    ApiCourseDetail course,
  ) async {
    // 1. If not authenticated, prompt in-app login/OTP popup first
    final authState = ref.read(authProvider);
    if (!authState.isAuthenticated) {
      final loggedIn = await RequireLoginDialog.show(context);
      if (!loggedIn || !ref.read(authProvider).isAuthenticated) return;
    }

    final user = ref.read(authProvider).user;
    if (user != null && user.activeRole != UserRole.farmer) {
      _showStudentOnlyDialog(context);
      return;
    }

    // Prompt for phone number if missing before enrollment
    if (user != null && user.phone.trim().isEmpty) {
      final completed = await CompleteSocialProfileDialog.show(context, user);
      if (!completed) return;
    }

    if (!context.mounted) return;

    if (_isEnrollingFree) return;
    setState(() => _isEnrollingFree = true);

    final targetId = course.id.isNotEmpty ? course.id : widget.courseId;
    debugPrint(
      '🎓 [CourseDetails] Enrolling free in course: ${course.title} ($targetId)',
    );

    try {
      final res = await ref
          .read(studentRepositoryProvider)
          .enrollFreeCourse(targetId);
      debugPrint('✅ [CourseDetails] Free enrollment success: $res');

      ref.invalidate(studentEnrollmentsProvider);

      if (context.mounted) {
        final slug = (course.slug != null && course.slug!.isNotEmpty)
            ? course.slug!
            : (res['course_slug']?.toString() ?? targetId);

        AppToast.showSuccess(
          context,
          tr(ref, 'Enrolled successfully! Enjoy your course. 🎓'),
          duration: const Duration(seconds: 2),
        );

        // Navigate directly to the Video Player / Course Screen!
        context.push('/player/$slug');
      }
    } catch (e) {
      debugPrint('❌ [CourseDetails] Free enrollment error: $e');
      if (context.mounted) {
        final errMsg = getUserFriendlyErrorMessage(e);
        final lower = errMsg.toLowerCase();
        if (lower.contains('already enrolled') ||
            lower.contains('already purchased')) {
          ref.invalidate(studentEnrollmentsProvider);
          final slug = (course.slug != null && course.slug!.isNotEmpty)
              ? course.slug!
              : targetId;
          context.push('/player/$slug');
        } else {
          AppToast.showFriendlyError(
            context,
            e,
            prefix: tr(ref, 'Failed to enroll'),
          );
        }
      }
    } finally {
      if (mounted) {
        setState(() => _isEnrollingFree = false);
      }
    }
  }

  Future<void> _toggleWishlist(ApiCourseDetail course) async {
    final authState = ref.read(authProvider);
    if (!authState.isAuthenticated) {
      final loggedIn = await RequireLoginDialog.show(context);
      if (!loggedIn || !ref.read(authProvider).isAuthenticated) return;
    }

    final user = ref.read(authProvider).user;
    if (user != null && user.activeRole != UserRole.farmer) {
      _showStudentOnlyDialog(context);
      return;
    }
    if (_isTogglingWishlist) return;
    _isTogglingWishlist = true;
    try {
      final effectiveId = course.id.isNotEmpty ? course.id : widget.courseId;
      final preview = ApiWishlistItem(
        id: '',
        targetId: effectiveId,
        type: 'course',
        title: course.title,
        slug:
            course.slug ??
            (widget.courseId.contains('-') ? widget.courseId : ''),
        thumbnail: course.thumbnail,
        price: course.price ?? '0.00',
        category: course.categoryDisplay ?? course.category ?? 'General',
        rating: 4.8,
      );
      final inWishlist = await ref
          .read(wishlistProvider.notifier)
          .toggleCourse(effectiveId, previewItem: preview);
      if (mounted) {
        AppToast.showWishlistToast(context, isAdded: inWishlist);
      }
    } catch (e) {
      if (mounted) {
        AppToast.show(
          context,
          e.toString().replaceAll('Exception: ', ''),
          isError: true,
        );
      }
    } finally {
      if (mounted) {
        _isTogglingWishlist = false;
      }
    }
  }

  // ── Build Screen ────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final courseAsync = ref.watch(courseDetailProvider(widget.courseId));
    final currentUser = ref.watch(authProvider).user;
    final isInstructor =
        currentUser?.isInstructor == true || currentUser?.isAdmin == true;
    final defaultHomeRoute = isInstructor
        ? RouteNames.instructorHome
        : RouteNames.farmerHome;
    debugPrint(
      '📱 [CourseDetailsScreen] build: courseId=${widget.courseId}, isInstructor=$isInstructor, status=${courseAsync.runtimeType}, hasValue=${courseAsync.hasValue}, hasError=${courseAsync.hasError}',
    );

    return PopScope(
      canPop: context.canPop(),
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        context.go(defaultHomeRoute);
      },
      child: Scaffold(
        backgroundColor: isDark ? AppColors.bgDark : Colors.white,
        appBar: AppBar(
          backgroundColor: isDark ? AppColors.bgDark : Colors.white,
          foregroundColor: isDark ? Colors.white : AppColors.inkDark,
          elevation: 0,
          scrolledUnderElevation: 0,
          leading: IconButton(
            icon: Icon(
              Icons.arrow_back,
              color: isDark ? Colors.white : AppColors.inkDark,
            ),
            onPressed: () {
              if (context.canPop()) {
                context.pop();
              } else {
                context.go(defaultHomeRoute);
              }
            },
          ),
          actions: [
            courseAsync.maybeWhen(
              data: (course) {
                if (isInstructor) return const SizedBox.shrink();
                final isSaved =
                    ref.watch(isWishlistedProvider(course.id)) ||
                    (course.slug != null &&
                        course.slug!.isNotEmpty &&
                        ref.watch(isWishlistedProvider(course.slug!))) ||
                    ref.watch(isWishlistedProvider(widget.courseId));

                return IconButton(
                  icon: Icon(
                    isSaved
                        ? Icons.favorite_rounded
                        : Icons.favorite_border_rounded,
                    color: isSaved
                        ? Colors.redAccent
                        : (isDark ? Colors.white : AppColors.inkDark),
                  ),
                  tooltip: isSaved ? 'Remove from Wishlist' : 'Add to Wishlist',
                  onPressed: _isTogglingWishlist
                      ? null
                      : () => _toggleWishlist(course),
                );
              },
              orElse: () => const SizedBox.shrink(),
            ),
            if (!isInstructor)
              IconButton(
                icon: Icon(
                  Icons.shopping_cart_outlined,
                  color: isDark ? Colors.white : AppColors.inkDark,
                ),
                tooltip: 'Cart',
                onPressed: () => context.push('/cart'),
              ),
          ],
        ),
        body: courseAsync.when(
          data: (course) {
            // Find first available preview video URL and preview lecture (prioritize lecture.isPreview)
            String? videoUrl = course.previewVideoUrl;
            ApiLecture? previewLecture;

            for (var section in course.sections) {
              for (var lecture in section.lectures) {
                if (lecture.isPreview &&
                    lecture.videoUrl != null &&
                    lecture.videoUrl!.isNotEmpty) {
                  if (videoUrl == null || videoUrl.isEmpty) {
                    videoUrl = lecture.videoUrl;
                  }
                  previewLecture ??= lecture;
                  break;
                }
              }
              if (previewLecture != null &&
                  videoUrl != null &&
                  videoUrl.isNotEmpty) {
                break;
              }
            }

            if (videoUrl == null || videoUrl.isEmpty) {
              for (var section in course.sections) {
                for (var lecture in section.lectures) {
                  if (lecture.videoUrl != null &&
                      lecture.videoUrl!.isNotEmpty) {
                    videoUrl = lecture.videoUrl;
                    previewLecture ??= lecture;
                    break;
                  }
                }
                if (videoUrl != null && videoUrl.isNotEmpty) break;
              }
            }

            final totalLectures = course.sections.fold<int>(
              0,
              (sum, s) => sum + s.lectures.length,
            );
            final isEnrolledInList =
                (course.id.isNotEmpty &&
                    ref.watch(isCourseEnrolledProvider(course.id))) ||
                ref.watch(isCourseEnrolledProvider(widget.courseId)) ||
                (course.slug != null &&
                    course.slug!.isNotEmpty &&
                    ref.watch(isCourseEnrolledProvider(course.slug!)));
            final isEnrolled =
                (course.isEnrolled == true ||
                    course.isEnrolled == 1 ||
                    course.isEnrolled == 'true') ||
                isEnrolledInList;

            return LayoutBuilder(
              builder: (context, constraints) {
                final isWide = constraints.maxWidth >= 900;

                if (isWide) {
                  // Desktop / Tablet 2-column layout matching Agrilearn website
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        flex: 3,
                        child: SingleChildScrollView(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              _buildHeroHeader(course, totalLectures),
                              Padding(
                                padding: const EdgeInsets.all(24),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    _buildWhatYouLearnCard(course, isDark),
                                    const SizedBox(height: 24),
                                    _buildCourseContent(
                                      course,
                                      isDark,
                                      isEnrolled,
                                    ),
                                    const SizedBox(height: 24),
                                    _buildDescriptionSection(course, isDark),
                                    const SizedBox(height: 24),
                                    _buildFeedbackSection(
                                      context,
                                      course,
                                      isDark,
                                      isEnrolled,
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 24),
                      SizedBox(
                        width: 380,
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.only(
                            top: 24,
                            right: 24,
                            bottom: 40,
                          ),
                          child: _buildPurchaseCard(
                            context,
                            course,
                            isDark,
                            isEnrolled,
                            previewVideoUrl: videoUrl,
                            previewBunnyId: previewLecture?.bunnyVideoId,
                            previewLecture: previewLecture,
                            isInstructor: isInstructor,
                          ),
                        ),
                      ),
                    ],
                  );
                }

                // Mobile Layout
                return NotificationListener<ScrollNotification>(
                  onNotification: (notification) {
                    if (notification is ScrollUpdateNotification) {
                      _checkVideoVisibilityOnScroll();
                    }
                    return false;
                  },
                  child: RefreshIndicator(
                    onRefresh: () async {
                      ref.invalidate(courseDetailProvider(widget.courseId));
                      ref.invalidate(studentEnrollmentsProvider);
                      // Wait briefly so Riverpod re-builds after invalidation
                      await Future.delayed(const Duration(milliseconds: 500));
                    },
                    color: AppColors.primaryGreen,
                    child: ListView(
                      physics: const AlwaysScrollableScrollPhysics(),
                      padding: EdgeInsets.zero,
                      children: [
                        // Video at the very top, followed by course info, pricing, and action buttons
                        _buildUdemyCourseOverview(
                          context,
                          course,
                          isDark,
                          isEnrolled,
                          totalLectures,
                          previewVideoUrl: videoUrl,
                          previewBunnyId: previewLecture?.bunnyVideoId,
                          previewLecture: previewLecture,
                          isInstructor: isInstructor,
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 8, 16, 90),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Divider(height: 32),
                              _buildWhatYouLearnCard(course, isDark),
                              const Divider(height: 32),
                              _buildCourseContent(course, isDark, isEnrolled),
                              const Divider(height: 32),
                              _buildDescriptionSection(course, isDark),
                              const Divider(height: 32),
                              _buildFeedbackSection(
                                context,
                                course,
                                isDark,
                                isEnrolled,
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            );
          },
          loading: () => ListView(
            padding: EdgeInsets.zero,
            physics: const NeverScrollableScrollPhysics(),
            children: [
              AspectRatio(
                aspectRatio: 16 / 9,
                child: Container(
                  color: isDark
                      ? const Color(0xFF1E2124)
                      : Colors.grey.shade200,
                  child: const Center(
                    child: Icon(
                      Icons.play_circle_fill,
                      size: 54,
                      color: Colors.black26,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 48),
              const Center(
                child: CircularProgressIndicator(color: AppColors.primaryGreen),
              ),
              const SizedBox(height: 16),
              const Center(
                child: Text(
                  'Loading course details...',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: AppColors.inkSoft,
                  ),
                ),
              ),
            ],
          ),
          error: (err, _) {
            final isOffline = isOfflineOrNetworkError(err);
            final cleanErr = err.toString().replaceFirst('Exception: ', '');
            final errLower = cleanErr.toLowerCase();
            final isNotApproved =
                !isOffline &&
                (errLower.contains('not approved') ||
                    errLower.contains('not published') ||
                    errLower.contains('not found') ||
                    errLower.contains('deleted') ||
                    errLower.contains('does not exist') ||
                    errLower.contains('404'));
            final isDeletedOrNotFound =
                !isOffline &&
                (errLower.contains('not found') ||
                    errLower.contains('deleted') ||
                    errLower.contains('does not exist') ||
                    errLower.contains('404'));

            return Center(
              child: Padding(
                padding: const EdgeInsets.all(28),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: isOffline
                            ? Colors.orange.withValues(alpha: 0.12)
                            : (isNotApproved
                                  ? Colors.amber.withValues(alpha: 0.12)
                                  : AppColors.error.withValues(alpha: 0.12)),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        isOffline
                            ? Icons.wifi_off_rounded
                            : (isDeletedOrNotFound
                                  ? Icons.remove_circle_outline_rounded
                                  : (isNotApproved
                                        ? Icons.hourglass_empty_rounded
                                        : Icons.error_outline_rounded)),
                        size: 48,
                        color: isOffline
                            ? Colors.orange
                            : (isDeletedOrNotFound
                                  ? Colors.grey.shade600
                                  : (isNotApproved
                                        ? Colors.amber[800]
                                        : AppColors.error)),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      isOffline
                          ? tr(ref, 'Unable to load course')
                          : (isDeletedOrNotFound
                                ? tr(ref, 'Course No Longer Available')
                                : (isNotApproved
                                      ? tr(ref, 'Course Not Available Yet')
                                      : tr(ref, 'Unable to Load Course'))),
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      isOffline
                          ? tr(
                              ref,
                              'No internet connection. Please try again later.',
                            )
                          : (isDeletedOrNotFound
                                ? tr(
                                    ref,
                                    'This course has been unpublished or removed by the instructor.',
                                  )
                                : (isNotApproved
                                      ? tr(
                                          ref,
                                          'This course has been announced by the instructor but is currently under draft review or awaiting admin approval.',
                                        )
                                      : cleanErr)),
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 13,
                        color: AppColors.inkSoft,
                        height: 1.4,
                      ),
                    ),
                    const SizedBox(height: 24),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 12,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          onPressed: () => context.pop(),
                          icon: const Icon(Icons.arrow_back_rounded, size: 18),
                          label: const Text('Go Back'),
                        ),
                        const SizedBox(width: 12),
                        FilledButton.icon(
                          style: FilledButton.styleFrom(
                            backgroundColor: AppColors.primaryGreen,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 12,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          onPressed: () => ref.invalidate(
                            courseDetailProvider(widget.courseId),
                          ),
                          icon: const Icon(Icons.refresh_rounded, size: 18),
                          label: const Text('Retry'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        ),
        bottomNavigationBar: null,
      ),
    );
  }

  // ── Hero Header ─────────────────────────────────────────────────────────────

  Widget _buildHeroHeader(ApiCourseDetail course, int totalLectures) {
    final categoryText =
        course.categoryDisplay ??
        course.resolvedCategoryName ??
        CourseCategory.fromValue(course.category)?.display ??
        'AGRIBUSINESS';
    final instructor = course.instructorName ?? 'Instructor';

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
      decoration: const BoxDecoration(
        color: Color(0xFF1E2124), // Modern charcoal editorial dark header
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Category Pill
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: AppColors.editorialSecondary.withValues(alpha: 0.25),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: AppColors.editorialSecondary.withValues(alpha: 0.6),
              ),
            ),
            child: Text(
              categoryText.toUpperCase(),
              style: const TextStyle(
                color: Color(0xFFC3C0FF),
                fontSize: 11,
                fontWeight: FontWeight.bold,
                letterSpacing: 0.8,
              ),
            ),
          ),
          const SizedBox(height: 12),

          // Course Title
          Text(
            course.title,
            style: const TextStyle(
              fontSize: 24,
              fontWeight: FontWeight.bold,
              color: Colors.white,
              height: 1.25,
            ),
          ),
          const SizedBox(height: 8),

          // Short Description / Subtitle
          if (course.shortDescription != null &&
              course.shortDescription!.isNotEmpty)
            Text(
              course.shortDescription!,
              style: TextStyle(
                fontSize: 14,
                color: Colors.white.withValues(alpha: 0.85),
                height: 1.4,
              ),
            ),
          const SizedBox(height: 16),

          // Metrics / Stat Chips Row
          Wrap(
            spacing: 12,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              // Rating Badge
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.star_rounded,
                      color: AppColors.signalYellow,
                      size: 16,
                    ),
                    SizedBox(width: 4),
                    Text(
                      'New (0 reviews)',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              // Lectures count
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.video_collection_outlined,
                    color: Colors.white.withValues(alpha: 0.7),
                    size: 15,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    '$totalLectures Lectures',
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.9),
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
              // Duration
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.access_time_rounded,
                    color: Colors.white.withValues(alpha: 0.7),
                    size: 15,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    _formatCourseDuration(course),
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.9),
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 18),

          // Instructor Attribution
          () {
            final currentUser = ref.watch(authProvider).user;
            final isCurrentInstructor = currentUser?.isInstructor == true &&
                currentUser?.fullName.trim().toLowerCase() == instructor.trim().toLowerCase();
            final bool canNavigate = instructor.isNotEmpty && instructor != 'Instructor' && !isCurrentInstructor;

            return InkWell(
              onTap: canNavigate
                  ? () {
                      context.push(
                        '/farmer/instructor/${Uri.encodeComponent(instructor)}',
                      );
                    }
                  : null,
              borderRadius: BorderRadius.circular(10),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircleAvatar(
                      radius: 18,
                      backgroundColor: AppColors.primaryGreen,
                      backgroundImage:
                          course.instructorAvatar != null &&
                              course.instructorAvatar!.isNotEmpty
                          ? NetworkImage(course.instructorAvatar!)
                          : null,
                      child:
                          course.instructorAvatar == null ||
                              course.instructorAvatar!.isEmpty
                          ? Text(
                              instructor.isNotEmpty
                                  ? instructor[0].toUpperCase()
                                  : 'I',
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                                color: Colors.white,
                              ),
                            )
                          : null,
                    ),
                    const SizedBox(width: 10),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          tr(ref, 'Created by'),
                          style: TextStyle(
                            fontSize: 11,
                            color: Colors.white.withValues(alpha: 0.6),
                          ),
                        ),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              instructor,
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.bold,
                                color: Colors.white,
                              ),
                            ),
                            if (canNavigate) ...[
                              const SizedBox(width: 4),
                              Icon(
                                Icons.chevron_right_rounded,
                                size: 16,
                                color: Colors.white.withValues(alpha: 0.7),
                              ),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          }(),
        ],
      ),
    );
  }

  // ── Video Preview Player ──────────────────────────────────────────────────

  Widget _buildVideoPreview(
    BuildContext context,
    ApiCourseDetail course, {
    String? previewVideoUrl,
    String? previewBunnyId,
    ApiLecture? previewLecture,
    bool isEnrolled = false,
    BorderRadius? borderRadius,
  }) {
    final categoryText =
        course.categoryDisplay ??
        course.resolvedCategoryName ??
        CourseCategory.fromValue(course.category)?.display;

    return KeyedSubtree(
      key: _videoPreviewKey,
      child: ClipRRect(
        borderRadius: borderRadius ?? BorderRadius.zero,
        child: AspectRatio(
          aspectRatio: 16 / 9,
          child:
              _isPlayingVideo &&
                  _chewieController != null &&
                  _chewieController!.videoPlayerController.value.isInitialized
              ? Stack(
                  fit: StackFit.expand,
                  children: [
                    Chewie(controller: _chewieController!),
                    if (_mainPreviewLimitReached)
                      Positioned.fill(
                        child: Container(
                          color: Colors.black.withValues(alpha: 0.88),
                          padding: const EdgeInsets.symmetric(horizontal: 20),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Container(
                                padding: const EdgeInsets.all(8),
                                decoration: BoxDecoration(
                                  color: AppColors.primaryGreen.withValues(
                                    alpha: 0.2,
                                  ),
                                  shape: BoxShape.circle,
                                ),
                                child: const Icon(
                                  Icons.lock_outline_rounded,
                                  color: AppColors.primaryGreen,
                                  size: 26,
                                ),
                              ),
                              const SizedBox(height: 8),
                              const Text(
                                'Preview Time Limit Reached',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 14,
                                  fontWeight: FontWeight.bold,
                                ),
                                textAlign: TextAlign.center,
                              ),
                              const SizedBox(height: 4),
                              const Text(
                                'Enroll now to unlock full course and complete video access.',
                                style: TextStyle(
                                  color: Colors.white70,
                                  fontSize: 11,
                                ),
                                textAlign: TextAlign.center,
                              ),
                              const SizedBox(height: 10),
                              Wrap(
                                spacing: 8,
                                runSpacing: 6,
                                alignment: WrapAlignment.center,
                                children: [
                                  OutlinedButton.icon(
                                    style: OutlinedButton.styleFrom(
                                      foregroundColor: Colors.white70,
                                      side: const BorderSide(
                                        color: Colors.white38,
                                      ),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 4,
                                      ),
                                    ),
                                    onPressed: _replayMainSample,
                                    icon: const Icon(
                                      Icons.replay_rounded,
                                      size: 14,
                                    ),
                                    label: const Text(
                                      'Replay Sample',
                                      style: TextStyle(fontSize: 11),
                                    ),
                                  ),
                                  ElevatedButton.icon(
                                    style: ElevatedButton.styleFrom(
                                      backgroundColor: AppColors.primaryGreen,
                                      foregroundColor: Colors.white,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12,
                                        vertical: 4,
                                      ),
                                    ),
                                    onPressed: () {
                                      final rawPrice = course.price ?? '0.00';
                                      final parsedPrice =
                                          double.tryParse(rawPrice) ?? 0.0;
                                      if (parsedPrice == 0) {
                                        _handleEnrollFree(context, course);
                                      } else {
                                        _handleBuyNow(context, course);
                                      }
                                    },
                                    icon: const Icon(
                                      Icons.school_outlined,
                                      size: 14,
                                    ),
                                    label: Text(
                                      (double.tryParse(
                                                    course.price ?? '0.00',
                                                  ) ??
                                                  0.0) ==
                                              0
                                          ? tr(ref, 'Enroll for Free')
                                          : tr(ref, 'Enroll Now'),
                                      style: const TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                )
              : Stack(
                  fit: StackFit.expand,
                  children: [
                    // Thumbnail
                    course.thumbnail != null && course.thumbnail!.isNotEmpty
                        ? Image.network(
                            course.thumbnail!,
                            fit: BoxFit.cover,
                            errorBuilder: (_, __, ___) => Container(
                              color: const Color(0xFF1B2E21),
                              child: const Icon(
                                Icons.school,
                                size: 48,
                                color: AppColors.primaryGreen,
                              ),
                            ),
                          )
                        : Container(
                            color: const Color(0xFF1B2E21),
                            child: const Icon(
                              Icons.school,
                              size: 48,
                              color: AppColors.primaryGreen,
                            ),
                          ),
                    // Dark Gradient Overlay
                    Container(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            Colors.transparent,
                            Colors.black.withValues(alpha: 0.65),
                          ],
                        ),
                      ),
                    ),
                    // Top-Left Category Badge Overlay (Matches Web Catalog View)
                    if (categoryText != null &&
                        categoryText.trim().isNotEmpty &&
                        !_isPlayingVideo)
                      Positioned(
                        top: 14,
                        left: 14,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.65),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.35),
                              width: 1,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.3),
                                blurRadius: 4,
                                offset: const Offset(0, 1),
                              ),
                            ],
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.eco_rounded,
                                size: 13,
                                color: Color(0xFF86EFAC),
                              ),
                              const SizedBox(width: 5),
                              Text(
                                categoryText.trim(),
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.bold,
                                  letterSpacing: 0.3,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    // Loading indicator or "Preview this course" Play Button Overlay
                    if (_isLoadingVideo)
                      Container(
                        color: Colors.black54,
                        child: const Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              CircularProgressIndicator(
                                color: AppColors.primaryGreen,
                              ),
                              SizedBox(height: 10),
                              Text(
                                'Loading preview...',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                    else
                      Center(
                        child: Material(
                          color: Colors.transparent,
                          child: InkWell(
                            onTap: () {
                              if (previewVideoUrl != null &&
                                  previewVideoUrl.isNotEmpty) {
                                final limitSec =
                                    previewLecture?.previewDuration ??
                                    course.previewDuration ??
                                    30;
                                _initializePlayer(
                                  previewVideoUrl,
                                  autoPlay: true,
                                  bunnyId: previewBunnyId,
                                  previewLimit: isEnrolled
                                      ? null
                                      : Duration(seconds: limitSec),
                                );
                              } else {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text(
                                      'No preview video available for this course.',
                                    ),
                                  ),
                                );
                              }
                            },
                            borderRadius: BorderRadius.circular(50),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 18,
                                vertical: 12,
                              ),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    width: 60,
                                    height: 60,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      color: Colors.black.withValues(
                                        alpha: 0.45,
                                      ),
                                      border: Border.all(
                                        color: Colors.white,
                                        width: 2,
                                      ),
                                    ),
                                    child: const Icon(
                                      Icons.play_arrow_rounded,
                                      color: Colors.white,
                                      size: 38,
                                    ),
                                  ),
                                  const SizedBox(height: 10),
                                  Text(
                                    tr(ref, 'Preview this course'),
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 14,
                                      shadows: [
                                        Shadow(
                                          color: Colors.black87,
                                          blurRadius: 4,
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
        ),
      ),
    );
  }

  // ── Udemy-Style Mobile Course Overview ────────────────────────────────────

  Widget _buildUdemyCourseOverview(
    BuildContext context,
    ApiCourseDetail course,
    bool isDark,
    bool isEnrolled,
    int totalLectures, {
    String? previewVideoUrl,
    String? previewBunnyId,
    ApiLecture? previewLecture,
    bool isInstructor = false,
  }) {
    final inCart =
        (course.id.isNotEmpty &&
            ref.watch(isCourseInCartProvider(course.id))) ||
        ref.watch(isCourseInCartProvider(widget.courseId)) ||
        (course.slug != null &&
            course.slug!.isNotEmpty &&
            ref.watch(isCourseInCartProvider(course.slug!)));
    final isFreeCourse =
        course.price == null || course.price == '0' || course.price == '0.00';
    final priceText = isFreeCourse
        ? tr(ref, 'Free')
        : '₹${formatNum(ref, course.price)}';

    // Rating & reviews
    final ratingValue = course.averageRating ?? 4.8;
    final ratingDisplay = formatNum(
      ref,
      (ratingValue > 0 ? ratingValue : 4.8).toStringAsFixed(1),
    );
    final reviewCount = formatNum(ref, course.reviewCount ?? 248);

    // Language display
    final lang = course.language?.isNotEmpty == true
        ? (course.language![0].toUpperCase() +
              course.language!.substring(1).toLowerCase())
        : 'हिंदी';

    // Category display
    final categoryText =
        course.categoryDisplay ??
        course.resolvedCategoryName ??
        CourseCategory.fromValue(course.category)?.display;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 1. Top Video Preview Player
        _buildVideoPreview(
          context,
          course,
          previewVideoUrl: previewVideoUrl,
          previewBunnyId: previewBunnyId,
          previewLecture: previewLecture,
          isEnrolled: isEnrolled,
        ),

        // 2. Course Details Body Matching Mockup
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Badges Row: Category Badge & "BESTSELLER" Tag Pill
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  // Category Badge (Matches Web Catalog: "Organic Farming", "Soil Science", etc.)
                  if (categoryText != null && categoryText.trim().isNotEmpty)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: isDark
                            ? AppColors.primaryGreen.withValues(alpha: 0.2)
                            : const Color(0xFFE8F5E9),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: isDark
                              ? AppColors.primaryGreen.withValues(alpha: 0.5)
                              : const Color(0xFFA5D6A7),
                          width: 1,
                        ),
                      ),
                      child: Text(
                        tr(ref, categoryText.trim()),
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: isDark
                              ? const Color(0xFF86EFAC)
                              : const Color(0xFF1B5E20),
                          letterSpacing: 0.3,
                        ),
                      ),
                    ),

                  // "BESTSELLER" Tag Pill
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFEF3C7),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      tr(ref, 'BESTSELLER'),
                      style: const TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                        color: Color(0xFFB45309),
                        letterSpacing: 0.5,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),

              // Title
              Text(
                course.title,
                style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.bold,
                  color: isDark ? Colors.white : const Color(0xFF132A13),
                  height: 1.25,
                ),
              ),
              const SizedBox(height: 8),

              // Subtitle / Short Description
              if (course.shortDescription != null &&
                  course.shortDescription!.trim().isNotEmpty) ...[
                Text(
                  course.shortDescription!.trim(),
                  style: TextStyle(
                    fontSize: 13.5,
                    color: isDark ? Colors.white70 : const Color(0xFF4A5568),
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 12),
              ],

              // Rating, Reviews & Language Row: ★ 4.8 · 248 reviews [हिंदी]
              Row(
                children: [
                  const Icon(
                    Icons.star_rounded,
                    size: 16,
                    color: Color(0xFFF59E0B),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    ratingDisplay,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.bold,
                      color: isDark ? Colors.white : const Color(0xFF132A13),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    '· $reviewCount ${tr(ref, 'reviews')}',
                    style: TextStyle(
                      fontSize: 13,
                      color: isDark ? Colors.white60 : const Color(0xFF718096),
                    ),
                  ),
                  const Spacer(),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: isDark
                          ? AppColors.surfaceContainerHighDark
                          : const Color(0xFFE8F5E9),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      tr(ref, lang),
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        color: Color(0xFF2E7D32),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),

              // Created By Row (Clickable to Instructor Profile)
              if (course.instructorName != null &&
                  course.instructorName!.trim().isNotEmpty &&
                  course.instructorName != 'Instructor')
                () {
                  final currentUser = ref.watch(authProvider).user;
                  final isCurrentInstructor = currentUser?.isInstructor == true &&
                      currentUser?.fullName.trim().toLowerCase() ==
                          course.instructorName!.trim().toLowerCase();
                  final bool canNavigate = !isCurrentInstructor;

                  return InkWell(
                    onTap: canNavigate
                        ? () {
                            context.push(
                              '/farmer/instructor/${Uri.encodeComponent(course.instructorName!.trim())}',
                            );
                          }
                        : null,
                    borderRadius: BorderRadius.circular(8),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '${tr(ref, 'Created By')} ',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                              color: isDark
                                  ? Colors.white60
                                  : const Color(0xFF6B7280),
                            ),
                          ),
                          Flexible(
                            child: Text(
                              course.instructorName!.trim(),
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.bold,
                                color: canNavigate ? AppColors.primaryGreen : (isDark ? Colors.white70 : AppColors.inkDark),
                                decoration: canNavigate ? TextDecoration.underline : TextDecoration.none,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (canNavigate) ...[
                            const SizedBox(width: 4),
                            const Icon(
                              Icons.open_in_new_rounded,
                              size: 13,
                              color: AppColors.primaryGreen,
                            ),
                          ],
                        ],
                      ),
                    ),
                  );
                }(),
              const SizedBox(height: 14),

              // Primary Action Buttons Inline:
              if (isInstructor) ...[
                SizedBox(
                  width: double.infinity,
                  height: 48,
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: AppColors.primaryGreen,
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      elevation: 2,
                    ),
                    onPressed: () {
                      final targetId = course.id.isNotEmpty
                          ? course.id
                          : widget.courseId;
                      context.push('/instructor/manage-course/$targetId');
                    },
                    icon: const Icon(Icons.settings_outlined, size: 18),
                    label: Text(
                      tr(ref, 'Manage Course'),
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ),
              ] else if (isEnrolled) ...[
                SizedBox(
                  width: double.infinity,
                  height: 48,
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF1B4D2E),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    onPressed: () => context.push(
                      '/player/${course.slug ?? widget.courseId}',
                    ),
                    icon: const Icon(
                      Icons.play_circle_fill,
                      color: Colors.white,
                    ),
                    label: Text(
                      tr(ref, 'Start Learning (Enrolled)'),
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 15,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ] else if (isFreeCourse) ...[
                SizedBox(
                  width: double.infinity,
                  height: 48,
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF1B4D2E),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    onPressed: _isEnrollingFree
                        ? null
                        : () => _handleEnrollFree(context, course),
                    icon: _isEnrollingFree
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : const Icon(
                            Icons.school_outlined,
                            color: Colors.white,
                            size: 20,
                          ),
                    label: Text(
                      tr(ref, 'Enroll for Free'),
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 15,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ] else ...[
                SizedBox(
                  width: double.infinity,
                  height: 48,
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF1B4D2E),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    onPressed: () => _handleBuyNow(context, course),
                    child: Text(
                      '${tr(ref, 'Enroll now')} • $priceText',
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 15,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 10),

              // Button 2: 'Add to Cart' or 'Go to Cart' (hidden for free courses)
              if (!isEnrolled && !isInstructor && !isFreeCourse)
                SizedBox(
                  width: double.infinity,
                  height: 46,
                  child: inCart
                      ? OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            side: BorderSide(
                              color: isDark
                                  ? const Color(0xFF4ADE80)
                                  : const Color(0xFF1B4D2E),
                              width: 1.5,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          onPressed: () => context.push('/cart'),
                          icon: Icon(
                            Icons.shopping_cart_checkout_rounded,
                            size: 18,
                            color: isDark
                                ? const Color(0xFF4ADE80)
                                : const Color(0xFF1B4D2E),
                          ),
                          label: Text(
                            tr(ref, 'Go to Cart'),
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 14,
                              color: isDark
                                  ? const Color(0xFF4ADE80)
                                  : const Color(0xFF1B4D2E),
                            ),
                          ),
                        )
                      : FilledButton.icon(
                          style: FilledButton.styleFrom(
                            backgroundColor: isDark
                                ? const Color(0xFF243629)
                                : const Color(0xFFE8F3EB),
                            foregroundColor: isDark
                                ? const Color(0xFF4ADE80)
                                : const Color(0xFF1B4D2E),
                            elevation: 0,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          onPressed: _isAddingToCart
                              ? null
                              : () => _handleAddToCart(context, course),
                          icon: _isAddingToCart
                              ? SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: isDark
                                        ? const Color(0xFF4ADE80)
                                        : const Color(0xFF1B4D2E),
                                  ),
                                )
                              : Icon(
                                  Icons.add_shopping_cart_rounded,
                                  size: 18,
                                  color: isDark
                                      ? const Color(0xFF4ADE80)
                                      : const Color(0xFF1B4D2E),
                                ),
                          label: Text(
                            tr(ref, 'Add to Cart'),
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 14,
                              color: isDark
                                  ? const Color(0xFF4ADE80)
                                  : const Color(0xFF1B4D2E),
                            ),
                          ),
                        ),
                )
              else if (isInstructor || isEnrolled)
                SizedBox(
                  width: double.infinity,
                  height: 46,
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: isDark
                          ? const Color(0xFF243629)
                          : const Color(0xFFE8F3EB),
                      foregroundColor: isDark
                          ? const Color(0xFF4ADE80)
                          : const Color(0xFF1B4D2E),
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    onPressed: () {
                      if (previewVideoUrl != null &&
                          previewVideoUrl.isNotEmpty) {
                        final limitSec =
                            previewLecture?.previewDuration ??
                            course.previewDuration ??
                            30;
                        _initializePlayer(
                          previewVideoUrl,
                          autoPlay: true,
                          bunnyId: previewBunnyId,
                          previewLimit: isEnrolled
                              ? null
                              : Duration(seconds: limitSec),
                        );
                      } else {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text(
                              'No preview video available for this course.',
                            ),
                          ),
                        );
                      }
                    },
                    child: Text(
                      tr(ref, 'Preview free lesson'),
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 14,
                        color: isDark
                            ? const Color(0xFF4ADE80)
                            : const Color(0xFF1B4D2E),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  // ── Purchase Card ───────────────────────────────────────────────────────────

  Widget _buildPurchaseCard(
    BuildContext context,
    ApiCourseDetail course,
    bool isDark,
    bool isEnrolled, {
    String? previewVideoUrl,
    String? previewBunnyId,
    ApiLecture? previewLecture,
    bool isInstructor = false,
  }) {
    final priceText =
        course.price == null || course.price == '0' || course.price == '0.00'
        ? tr(ref, 'Free')
        : '₹${formatNum(ref, course.price)}';
    final isSaved =
        ref.watch(isWishlistedProvider(course.id)) ||
        (course.slug != null &&
            course.slug!.isNotEmpty &&
            ref.watch(isWishlistedProvider(course.slug!))) ||
        ref.watch(isWishlistedProvider(widget.courseId));
    final inCart =
        (course.id.isNotEmpty &&
            ref.watch(isCourseInCartProvider(course.id))) ||
        ref.watch(isCourseInCartProvider(widget.courseId)) ||
        (course.slug != null &&
            course.slug!.isNotEmpty &&
            ref.watch(isCourseInCartProvider(course.slug!)));

    return Container(
      decoration: BoxDecoration(
        color: isDark ? AppColors.cardDark : Colors.white,
        borderRadius: BorderRadius.circular(16),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.08),
            blurRadius: 18,
            offset: const Offset(0, 6),
          ),
        ],
        border: Border.all(
          color: isDark ? AppColors.lineDark : Colors.grey.shade200,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Media / Video Preview Header
          _buildVideoPreview(
            context,
            course,
            previewVideoUrl: previewVideoUrl,
            previewBunnyId: previewBunnyId,
            previewLecture: previewLecture,
            isEnrolled: isEnrolled,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
          ),

          // Price & Actions
          Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Price & Wishlist Row
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      priceText,
                      style: TextStyle(
                        fontSize: 28,
                        fontWeight: FontWeight.bold,
                        color: isDark ? Colors.white : Colors.black87,
                      ),
                    ),
                    if (!isInstructor)
                      Container(
                        height: 44,
                        width: 44,
                        decoration: BoxDecoration(
                          color: isSaved
                              ? Colors.red.withValues(alpha: 0.1)
                              : Colors.transparent,
                          border: Border.all(
                            color: isSaved
                                ? Colors.redAccent
                                : (isDark
                                      ? AppColors.lineDark
                                      : Colors.grey.shade300),
                          ),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: IconButton(
                          icon: Icon(
                            isSaved ? Icons.favorite : Icons.favorite_border,
                            color: isSaved
                                ? Colors.redAccent
                                : (isDark
                                      ? Colors.white70
                                      : Colors.grey.shade700),
                            size: 20,
                          ),
                          tooltip: isSaved
                              ? 'Remove from Wishlist'
                              : 'Add to Wishlist',
                          onPressed: _isTogglingWishlist
                              ? null
                              : () => _toggleWishlist(course),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 16),

                if (isInstructor) ...[
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: AppColors.primaryGreen,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                        elevation: 2,
                      ),
                      onPressed: () {
                        final targetId = course.id.isNotEmpty
                            ? course.id
                            : widget.courseId;
                        context.push('/instructor/manage-course/$targetId');
                      },
                      icon: const Icon(Icons.settings_outlined, size: 18),
                      label: const Text(
                        'Manage Course',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ),
                ] else if (isEnrolled) ...[
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: isDark
                            ? AppColors.editorialSecondary
                            : AppColors.editorialPrimary,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      onPressed: () => context.push(
                        '/player/${course.slug ?? widget.courseId}',
                      ),
                      icon: const Icon(Icons.play_circle_fill),
                      label: const Text(
                        'Start Learning (Enrolled)',
                        style: TextStyle(fontWeight: FontWeight.bold),
                      ),
                    ),
                  ),
                ] else if (inCart) ...[
                  // "Go to Cart" button matching Screenshot 5!
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: AppColors.editorialSecondary,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                        elevation: 2,
                      ),
                      onPressed: () {
                        debugPrint(
                          '🛒 [CourseDetails] Navigating to cart from Go to Cart button',
                        );
                        context.push('/cart');
                      },
                      icon: const Icon(Icons.shopping_cart_outlined, size: 18),
                      label: const Text(
                        'Go to Cart',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ] else if ((double.tryParse(course.price ?? '') ?? 0.0) == 0) ...[
                  // 1-Click Free Enrollment Button (Hide Add to Cart)
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: isDark
                            ? AppColors.editorialSecondary
                            : AppColors.editorialPrimary,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                        elevation: 2,
                      ),
                      onPressed: _isEnrollingFree
                          ? null
                          : () => _handleEnrollFree(context, course),
                      icon: _isEnrollingFree
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(
                              Icons.school_outlined,
                              size: 18,
                              color: Colors.white,
                            ),
                      label: Text(
                        tr(ref, 'Enroll for Free'),
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.bold,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ] else ...[
                  // Action Buttons Row: [Add to Cart] and [Buy Now] (Same size, side-by-side)
                  Row(
                    children: [
                      Expanded(
                        child: SizedBox(
                          height: 48,
                          child: FilledButton(
                            style: FilledButton.styleFrom(
                              backgroundColor: isDark
                                  ? AppColors.editorialSecondary
                                  : AppColors.editorialPrimary,
                              foregroundColor: Colors.white,
                              padding: EdgeInsets.zero,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                              elevation: 2,
                            ),
                            onPressed: _isAddingToCart
                                ? null
                                : () => _handleAddToCart(context, course),
                            child: _isAddingToCart
                                ? const SizedBox(
                                    width: 20,
                                    height: 20,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Colors.white,
                                    ),
                                  )
                                : const Text(
                                    'Add to Cart',
                                    style: TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.bold,
                                      color: Colors.white,
                                    ),
                                  ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: SizedBox(
                          height: 48,
                          child: OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              side: BorderSide(
                                color: isDark
                                    ? AppColors.editorialSecondary
                                    : AppColors.editorialPrimary,
                                width: 1.5,
                              ),
                              padding: EdgeInsets.zero,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                            onPressed: () => _handleBuyNow(context, course),
                            child: Text(
                              'Buy Now',
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.bold,
                                color: isDark
                                    ? AppColors.editorialSecondary
                                    : AppColors.editorialPrimary,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 18),

                // Perks Checklist (exact from screenshot)
                _buildPerkItem(
                  Icons.all_inclusive_rounded,
                  'Full lifetime access',
                  isDark,
                ),
                _buildPerkItem(
                  Icons.devices_rounded,
                  'Access on mobile and TV',
                  isDark,
                ),
                _buildPerkItem(
                  Icons.workspace_premium_outlined,
                  'Certificate of completion',
                  isDark,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPerkItem(IconData icon, String text, bool isDark) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          Icon(icon, size: 16, color: AppColors.primaryGreen),
          const SizedBox(width: 10),
          Text(
            text,
            style: TextStyle(
              fontSize: 12.5,
              color: isDark ? Colors.white70 : Colors.grey.shade700,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }

  // ── "What you'll learn" Card ────────────────────────────────────────────────

  Widget _buildWhatYouLearnCard(ApiCourseDetail course, bool isDark) {
    List<String> outcomes = [];
    if (course.whatYouLearn != null && course.whatYouLearn!.trim().isNotEmpty) {
      outcomes = course.whatYouLearn!
          .split('\n')
          .map((s) => s.trim().replaceAll(RegExp(r'^[-*•\d.]\s*'), ''))
          .where((s) => s.isNotEmpty)
          .toList();
    }

    if (outcomes.isEmpty) {
      outcomes = [
        'Understand the fundamentals of this agricultural topic.',
        'Learn practical skills you can apply to your farm today.',
        'Discover modern tools and techniques for better yields.',
        'Gain a certificate upon completion of the course.',
      ];
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          tr(ref, "What you will learn"),
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.bold,
            color: isDark ? Colors.white : const Color(0xFF132A13),
          ),
        ),
        const SizedBox(height: 12),
        ...outcomes.map(
          (item) => Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(
                  Icons.check_rounded,
                  color: Color(0xFF2E7D32),
                  size: 17,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    tr(ref, item),
                    style: TextStyle(
                      fontSize: 13,
                      color: isDark ? Colors.white70 : const Color(0xFF4A5568),
                      height: 1.35,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  // ── Course Content Accordion ────────────────────────────────────────────────

  Widget _buildCourseContent(
    ApiCourseDetail course,
    bool isDark,
    bool isEnrolled,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          tr(ref, 'Course curriculum'),
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.bold,
            color: isDark ? Colors.white : const Color(0xFF132A13),
          ),
        ),
        const SizedBox(height: 12),

        if (course.sections.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(
              tr(ref, 'No curriculum sections published yet.'),
              style: TextStyle(
                color: isDark ? Colors.white60 : Colors.grey.shade600,
                fontSize: 13,
              ),
            ),
          )
        else
          ...course.sections.asMap().entries.map((entry) {
            final sIdx = entry.key;
            final section = entry.value;
            final isExpanded = _sectionExpanded[section.id] ?? (sIdx == 0);
            final durationMins = section.lectures.fold<int>(
              0,
              (sum, l) => sum + ((l.duration ?? 300) ~/ 60),
            );

            return Container(
              margin: const EdgeInsets.only(bottom: 10),
              decoration: BoxDecoration(
                color: isDark ? AppColors.cardDark : Colors.white,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: isDark ? AppColors.lineDark : AppColors.lineLight,
                ),
              ),
              child: Column(
                children: [
                  // Section Header Card Matching Mockup
                  InkWell(
                    borderRadius: BorderRadius.circular(16),
                    onTap: () {
                      setState(() {
                        _sectionExpanded[section.id] = !isExpanded;
                      });
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 12,
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 38,
                            height: 38,
                            decoration: BoxDecoration(
                              color: isDark
                                  ? AppColors.surfaceContainerHighDark
                                  : const Color(0xFFE8F3EB),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: const Center(
                              child: Icon(
                                Icons.play_arrow_rounded,
                                size: 22,
                                color: Color(0xFF1B4D2E),
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  section.title,
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 14,
                                    color: isDark
                                        ? Colors.white
                                        : const Color(0xFF132A13),
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  '${formatNum(ref, section.lectures.length)} ${tr(ref, "lessons")} · ${formatNum(ref, durationMins > 0 ? durationMins : 24)} ${tr(ref, "min")}',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: isDark
                                        ? Colors.white60
                                        : const Color(0xFF718096),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Icon(
                            isExpanded
                                ? Icons.keyboard_arrow_up_rounded
                                : Icons.chevron_right_rounded,
                            size: 20,
                            color: isDark
                                ? Colors.grey.shade400
                                : Colors.grey.shade600,
                          ),
                        ],
                      ),
                    ),
                  ),

                  // Lectures List
                  if (isExpanded) ...[
                    Divider(
                      height: 1,
                      color: isDark ? AppColors.lineDark : Colors.grey.shade200,
                    ),
                    if (section.lectures.isEmpty)
                      Padding(
                        padding: const EdgeInsets.all(14),
                        child: Text(
                          'No lectures in this module.',
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.grey.shade500,
                          ),
                        ),
                      )
                    else
                      ListView.separated(
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        itemCount: section.lectures.length,
                        separatorBuilder: (_, __) => Divider(
                          height: 1,
                          color: isDark
                              ? AppColors.lineDark
                              : Colors.grey.shade100,
                        ),
                        itemBuilder: (context, lIdx) {
                          final lecture = section.lectures[lIdx];
                          return _buildLectureItem(
                            lecture,
                            isDark,
                            isEnrolled,
                            course: course,
                          );
                        },
                      ),
                  ],
                ],
              ),
            );
          }),

        const SizedBox(height: 10),
        // "Meet your Instructor" Card Matching Mockup
        () {
          final inst = course.instructorName;
          final currentUser = ref.watch(authProvider).user;
          final isCurrentInstructor = currentUser?.isInstructor == true &&
              inst != null &&
              currentUser?.fullName.trim().toLowerCase() == inst.trim().toLowerCase();
          final bool canNavigate = inst != null &&
              inst.trim().isNotEmpty &&
              inst != 'Instructor' &&
              !isCurrentInstructor;

          return InkWell(
            onTap: canNavigate
                ? () {
                    context.push(
                      '/farmer/instructor/${Uri.encodeComponent(inst.trim())}',
                    );
                  }
                : null,
            borderRadius: BorderRadius.circular(16),
            child: Container(
              decoration: BoxDecoration(
                color: isDark ? AppColors.cardDark : Colors.white,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: isDark ? AppColors.lineDark : AppColors.lineLight,
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                child: Row(
                  children: [
                    CircleAvatar(
                      radius: 19,
                      backgroundColor: isDark
                          ? AppColors.surfaceContainerHighDark
                          : const Color(0xFFE8F3EB),
                      backgroundImage:
                          course.instructorAvatar != null &&
                              course.instructorAvatar!.isNotEmpty
                          ? NetworkImage(course.instructorAvatar!)
                          : null,
                      child:
                          course.instructorAvatar == null ||
                              course.instructorAvatar!.isEmpty
                          ? const Icon(
                              Icons.person_rounded,
                              size: 20,
                              color: Color(0xFF1B4D2E),
                            )
                          : null,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            tr(ref, 'Meet your Instructor'),
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 14,
                              color: isDark
                                  ? Colors.white
                                  : const Color(0xFF132A13),
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            course.instructorName ??
                                tr(ref, 'Agriculture Specialist'),
                            style: TextStyle(
                              fontSize: 11,
                              color: isDark
                                  ? Colors.white60
                                  : const Color(0xFF718096),
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (canNavigate)
                      const Icon(
                        Icons.chevron_right_rounded,
                        color: Colors.grey,
                        size: 20,
                      ),
                  ],
                ),
              ),
            ),
          );
        }(),
      ],
    );
  }

  Widget _buildLectureItem(
    ApiLecture lecture,
    bool isDark,
    bool isEnrolled, {
    required ApiCourseDetail course,
  }) {
    final hasPreview = lecture.isPreview;
    final canPlay = isEnrolled || hasPreview;

    return InkWell(
      onTap: () {
        if (canPlay) {
          if (isEnrolled) {
            context.push('/player/${widget.courseId}');
          } else if (lecture.videoUrl != null && lecture.videoUrl!.isNotEmpty) {
            _openFreePreviewModal(
              context: context,
              course: course,
              lecture: lecture,
            );
          } else {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text(
                  '⚠️ No preview video has been uploaded for this lecture yet.',
                ),
                backgroundColor: AppColors.error,
                duration: Duration(seconds: 3),
              ),
            );
          }
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                '🔒 This lecture is locked. Enroll in course to unlock full access.',
              ),
              duration: Duration(milliseconds: 2000),
            ),
          );
        }
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          children: [
            Icon(
              canPlay ? Icons.play_circle_outline : Icons.lock_outline_rounded,
              size: 18,
              color: canPlay ? AppColors.primaryGreen : Colors.grey.shade500,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                lecture.title,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  color: isDark ? Colors.white : Colors.black87,
                ),
              ),
            ),
            if (hasPreview && !isEnrolled) ...[
              Container(
                margin: const EdgeInsets.only(right: 8),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: AppColors.signalYellow.withValues(alpha: 0.18),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(
                    color: AppColors.signalYellow.withValues(alpha: 0.4),
                  ),
                ),
                child: Text(
                  tr(ref, 'Free Preview'),
                  style: const TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                    color: Color(0xFFB28700),
                  ),
                ),
              ),
            ],
            if (lecture.durationFormatted != null &&
                lecture.durationFormatted!.isNotEmpty)
              Text(
                lecture.durationFormatted!,
                style: TextStyle(
                  fontSize: 11,
                  color: isDark ? Colors.grey.shade400 : Colors.grey.shade600,
                ),
              )
            else if (lecture.duration != null && lecture.duration! > 0)
              Text(
                '${(lecture.duration! / 60).ceil()}m',
                style: TextStyle(
                  fontSize: 11,
                  color: isDark ? Colors.grey.shade400 : Colors.grey.shade600,
                ),
              ),
          ],
        ),
      ),
    );
  }

  // ── Description Section ─────────────────────────────────────────────────────

  Widget _buildDescriptionSection(ApiCourseDetail course, bool isDark) {
    final desc =
        course.description ??
        course.shortDescription ??
        tr(ref, 'No description provided.');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          tr(ref, 'Description'),
          style: TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.bold,
            color: isDark ? Colors.white : AppColors.inkDark,
          ),
        ),
        const SizedBox(height: 12),
        Text(
          desc,
          style: TextStyle(
            fontSize: 14,
            height: 1.6,
            color: isDark ? Colors.white70 : Colors.black87,
          ),
        ),
      ],
    );
  }

  // ── Student Feedback Section ────────────────────────────────────────────────

  Widget _buildFeedbackSection(
    BuildContext context,
    ApiCourseDetail course,
    bool isDark,
    bool isEnrolled,
  ) {
    final slug = course.slug ?? widget.courseId;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              tr(ref, 'Student Feedback'),
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
                color: isDark ? Colors.white : Colors.black87,
              ),
            ),
            if (isEnrolled)
              TextButton.icon(
                style: TextButton.styleFrom(
                  foregroundColor: AppColors.primaryGreen,
                ),
                onPressed: () => CourseReviewModal.show(
                  context,
                  courseId: widget.courseId,
                  courseSlug: slug,
                  courseTitle: course.title,
                ),
                icon: const Icon(Icons.rate_review_outlined, size: 18),
                label: Text(
                  tr(ref, 'Write a Review'),
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
              ),
          ],
        ),
        const SizedBox(height: 12),
        Consumer(
          builder: (context, ref, _) {
            final reviewsAsync = ref.watch(courseReviewsProvider(slug));
            return reviewsAsync.when(
              loading: () => const Center(
                child: Padding(
                  padding: EdgeInsets.all(16),
                  child: CircularProgressIndicator(
                    color: AppColors.primaryGreen,
                  ),
                ),
              ),
              error: (_, __) => const SizedBox.shrink(),
              data: (reviews) {
                if (reviews.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          tr(
                            ref,
                            'No reviews yet. Be the first to review after enrolling!',
                          ),
                          style: TextStyle(
                            color: isDark ? Colors.white60 : AppColors.inkSoft,
                            fontSize: 13,
                          ),
                        ),
                        if (isEnrolled) ...[
                          const SizedBox(height: 12),
                          ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: AppColors.primaryGreen,
                              foregroundColor: Colors.white,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(8),
                              ),
                            ),
                            onPressed: () => CourseReviewModal.show(
                              context,
                              courseId: widget.courseId,
                              courseSlug: slug,
                              courseTitle: course.title,
                            ),
                            icon: const Icon(Icons.star_rounded, size: 18),
                            label: Text(tr(ref, 'Leave a Review')),
                          ),
                        ],
                      ],
                    ),
                  );
                }

                return Column(
                  children: reviews.map((review) {
                    return Container(
                      margin: const EdgeInsets.only(bottom: 16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              CircleAvatar(
                                radius: 18,
                                backgroundColor: AppColors.primaryGreen
                                    .withValues(alpha: 0.15),
                                backgroundImage:
                                    review.studentAvatar != null &&
                                        review.studentAvatar!.isNotEmpty
                                    ? NetworkImage(review.studentAvatar!)
                                    : null,
                                child:
                                    review.studentAvatar == null ||
                                        review.studentAvatar!.isEmpty
                                    ? Text(
                                        review.studentName.isNotEmpty
                                            ? review.studentName[0]
                                                  .toUpperCase()
                                            : 'U',
                                        style: const TextStyle(
                                          fontWeight: FontWeight.bold,
                                          color: AppColors.primaryGreen,
                                        ),
                                      )
                                    : null,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      review.studentName,
                                      style: const TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: 13,
                                      ),
                                    ),
                                    Row(
                                      children: [
                                        ...List.generate(5, (sIdx) {
                                          return Icon(
                                            sIdx < review.rating
                                                ? Icons.star_rounded
                                                : Icons.star_outline_rounded,
                                            size: 14,
                                            color: sIdx < review.rating
                                                ? const Color(0xFFFFB800)
                                                : Colors.grey.shade400,
                                          );
                                        }),
                                        if (review.createdAt != null) ...[
                                          const SizedBox(width: 6),
                                          Text(
                                            DateFormat.yMMMd().format(
                                              review.createdAt!,
                                            ),
                                            style: const TextStyle(
                                              color: AppColors.inkSoft,
                                              fontSize: 11,
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                          if (review.comment.isNotEmpty) ...[
                            const SizedBox(height: 8),
                            Text(
                              review.comment,
                              style: TextStyle(
                                color: isDark
                                    ? Colors.white70
                                    : AppColors.inkDark,
                                fontSize: 13,
                                height: 1.3,
                              ),
                            ),
                          ],
                          if (review.instructorReply != null &&
                              review.instructorReply!.trim().isNotEmpty) ...[
                            const SizedBox(height: 10),
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: isDark
                                    ? Colors.white.withValues(alpha: 0.05)
                                    : AppColors.primaryGreen.withValues(
                                        alpha: 0.07,
                                      ),
                                borderRadius: BorderRadius.circular(10),
                                border: const Border(
                                  left: BorderSide(
                                    color: AppColors.primaryGreen,
                                    width: 3.5,
                                  ),
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Container(
                                        width: 7,
                                        height: 7,
                                        decoration: const BoxDecoration(
                                          color: AppColors.skyBlue,
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        review.instructorName?.isNotEmpty ==
                                                    true &&
                                                review.instructorName !=
                                                    'Instructor'
                                            ? '${review.instructorName} (Instructor):'
                                            : 'Instructor Reply:',
                                        style: const TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.bold,
                                          color: AppColors.primaryGreen,
                                        ),
                                      ),
                                      if (review.instructorReplyCreatedAt !=
                                          null) ...[
                                        const Spacer(),
                                        Text(
                                          DateFormat.yMMMd().format(
                                            review.instructorReplyCreatedAt!,
                                          ),
                                          style: const TextStyle(
                                            fontSize: 11,
                                            color: AppColors.inkSoft,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    review.instructorReply!,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      color: isDark
                                          ? Colors.white70
                                          : AppColors.inkDark,
                                      height: 1.35,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ],
                      ),
                    );
                  }).toList(),
                );
              },
            );
          },
        ),
      ],
    );
  }
}

/// Free Preview Video Player Modal Sheet
/// Provides full mobile playback parity with the Agrilearn web portal.
class _FreePreviewModalSheet extends ConsumerStatefulWidget {
  const _FreePreviewModalSheet({
    required this.course,
    required this.lecture,
    required this.onEnroll,
    this.showEnrollButton = true,
    this.token,
  });

  final ApiCourseDetail course;
  final ApiLecture lecture;
  final VoidCallback onEnroll;
  final bool showEnrollButton;
  final String? token;

  @override
  ConsumerState<_FreePreviewModalSheet> createState() =>
      _FreePreviewModalSheetState();
}

class _FreePreviewModalSheetState
    extends ConsumerState<_FreePreviewModalSheet> {
  Duration get _effectivePreviewLimit {
    // 1. Lecture-specific previewDuration parameter set by instructor
    final lectureSec = widget.lecture.previewDuration;
    if (lectureSec != null && lectureSec > 0) {
      return Duration(seconds: lectureSec);
    }
    // 2. Course-level previewDuration fallback
    final courseSec = widget.course.previewDuration;
    if (courseSec != null && courseSec > 0) {
      return Duration(seconds: courseSec);
    }
    // 3. Platform default preview time limit (30 seconds)
    return const Duration(seconds: 30);
  }

  VideoPlayerController? _controller;
  ChewieController? _chewieController;
  bool _isLoading = true;
  String? _error;
  bool _previewLimitReached = false;
  bool _isReplaying = false;
  String _selectedQuality = 'Auto';
  String? _activeBaseStreamUrl;

  @override
  void initState() {
    super.initState();
    _startPreview();
  }

  void _onVideoPlayerTick() {
    if (_controller == null || !_controller!.value.isInitialized) return;
    if (_isReplaying) return;
    final currentPos = _controller!.value.position;
    final totalDuration = _controller!.value.duration;
    final limit = _effectivePreviewLimit;

    // Apply preview cutoff once position reaches the designated preview duration limit
    if (totalDuration > limit && currentPos >= limit) {
      if (_controller!.value.isPlaying) {
        _controller!.pause();
      }
      if (!_previewLimitReached) {
        _controller!.seekTo(limit);
        if (_chewieController != null && _chewieController!.isFullScreen) {
          _chewieController!.exitFullScreen();
        }
        if (mounted) {
          setState(() {
            _previewLimitReached = true;
          });
        }
      }
    } else if (_previewLimitReached && currentPos < limit) {
      if (mounted) {
        setState(() {
          _previewLimitReached = false;
        });
      }
    }
  }

  Future<void> _replaySample() async {
    if (_controller == null) return;
    _isReplaying = true;
    setState(() => _previewLimitReached = false);
    try {
      await _controller!.pause();
      await _controller!.seekTo(Duration.zero);
      await _controller!.play();
    } catch (e) {
      debugPrint('⚠️ [PreviewModal] Replay failed: $e');
    } finally {
      _isReplaying = false;
    }
  }

  Future<void> _startPreview() async {
    setState(() {
      _isLoading = true;
      _error = null;
      _previewLimitReached = false;
    });

    final videoUrl = widget.lecture.videoUrl;
    if (videoUrl == null || videoUrl.isEmpty) {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _error = 'No preview video URL available.';
        });
      }
      return;
    }

    try {
      final resolved = await CourseDetailsScreen.resolveVideoStream(
        videoUrl,
        bunnyId: widget.lecture.bunnyVideoId,
        authToken: widget.token,
      );
      _activeBaseStreamUrl = resolved.primaryUrl;
      final effectiveUrl = resolveQualityStreamUrl(
        resolved.primaryUrl,
        _selectedQuality,
      );

      bool initialized = false;

      // Attempt 1: Primary Stream URL with headers
      try {
        _controller = VideoPlayerController.networkUrl(
          Uri.parse(effectiveUrl),
          httpHeaders: resolved.headers,
        );
        await _controller!.initialize().timeout(const Duration(seconds: 10));
        initialized = true;
      } catch (e1) {
        debugPrint('⚠️ [PreviewModal] Primary stream init failed: $e1');
      }

      // Attempt 2: Fallback MP4 URL if primary HLS failed
      if (!initialized &&
          resolved.fallbackUrl != null &&
          resolved.fallbackUrl != resolved.primaryUrl) {
        await _controller?.dispose();
        try {
          _controller = VideoPlayerController.networkUrl(
            Uri.parse(resolved.fallbackUrl!),
            httpHeaders: resolved.headers,
          );
          await _controller!.initialize().timeout(const Duration(seconds: 10));
          initialized = true;
        } catch (e2) {
          debugPrint('⚠️ [PreviewModal] Fallback stream init failed: $e2');
        }
      }

      // Attempt 3: No-headers retry
      if (!initialized) {
        await _controller?.dispose();
        try {
          _controller = VideoPlayerController.networkUrl(
            Uri.parse(effectiveUrl),
          );
          await _controller!.initialize().timeout(const Duration(seconds: 10));
          initialized = true;
        } catch (e3) {
          debugPrint('⚠️ [PreviewModal] No-header stream init failed: $e3');
        }
      }

      if (!initialized) {
        throw Exception('Could not stream preview video.');
      }

      if (!mounted) return;

      _controller!.addListener(_onVideoPlayerTick);

      _chewieController = ChewieController(
        videoPlayerController: _controller!,
        autoPlay: true,
        looping: false,
        allowFullScreen: true,
        allowMuting: true,
        showControls: true,
        showOptions: true,
        additionalOptions: (context) {
          if (_activeBaseStreamUrl == null ||
              !_activeBaseStreamUrl!.startsWith('http')) {
            return [];
          }
          return [
            OptionItem(
              onTap: (ctx) {
                Navigator.of(ctx).pop();
                _showModalQualitySelectionSheet(context);
              },
              iconData: Icons.tune_rounded,
              title: 'Quality',
              subtitle: _selectedQuality,
            ),
          ];
        },
        materialProgressColors: ChewieProgressColors(
          playedColor: AppColors.primaryGreen,
          handleColor: AppColors.primaryGreen,
          backgroundColor: AppColors.lineLight,
          bufferedColor: AppColors.canopyStart,
        ),
      );

      setState(() => _isLoading = false);
    } catch (e) {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _error =
              'Unable to stream this preview video. Please check your internet connection.';
        });
      }
    }
  }

  void _showModalQualitySelectionSheet(BuildContext sheetContext) {
    final isDark = Theme.of(sheetContext).brightness == Brightness.dark;

    final qualities = [
      {
        'value': 'Auto',
        'title': 'Auto (Recommended)',
        'desc': 'Adjusts resolution dynamically based on network',
        'icon': Icons.auto_awesome_rounded,
      },
      {
        'value': '480p',
        'title': '480p (High)',
        'desc': 'Clear picture quality, best on Wi-Fi',
        'icon': Icons.hd_outlined,
      },
      {
        'value': '360p',
        'title': '360p (Standard)',
        'desc': 'Balanced video quality & data usage',
        'icon': Icons.smart_display_outlined,
      },
      {
        'value': '240p',
        'title': '240p (Data Saver)',
        'desc': 'Lowest data usage, suitable for weak cellular',
        'icon': Icons.data_saver_on_outlined,
      },
    ];

    showModalBottomSheet(
      context: sheetContext,
      useRootNavigator: true,
      backgroundColor: isDark ? AppColors.cardDark : AppColors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Row(
                      children: [
                        const Icon(
                          Icons.tune_rounded,
                          color: AppColors.primaryGreen,
                          size: 22,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          'Video Playback Quality',
                          style: Theme.of(ctx).textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                    IconButton(
                      icon: const Icon(Icons.close_rounded, size: 20),
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                ...qualities.map((item) {
                  final value = item['value'] as String;
                  final isSelected = _selectedQuality == value;
                  return InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () {
                      Navigator.pop(ctx);
                      if (!isSelected) {
                        _changeModalVideoQuality(value);
                      }
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        vertical: 12,
                        horizontal: 12,
                      ),
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      decoration: BoxDecoration(
                        color: isSelected
                            ? AppColors.primaryGreen.withValues(alpha: 0.1)
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(12),
                        border: isSelected
                            ? Border.all(
                                color: AppColors.primaryGreen.withValues(
                                  alpha: 0.3,
                                ),
                              )
                            : null,
                      ),
                      child: Row(
                        children: [
                          Icon(
                            item['icon'] as IconData,
                            size: 20,
                            color: isSelected
                                ? AppColors.primaryGreen
                                : AppColors.inkSoft,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  item['title'] as String,
                                  style: Theme.of(ctx).textTheme.bodyMedium
                                      ?.copyWith(
                                        fontWeight: isSelected
                                            ? FontWeight.bold
                                            : FontWeight.w500,
                                        color: isSelected
                                            ? AppColors.primaryGreen
                                            : null,
                                      ),
                                ),
                                Text(
                                  item['desc'] as String,
                                  style: Theme.of(ctx).textTheme.bodySmall
                                      ?.copyWith(
                                        fontSize: 11,
                                        color: AppColors.inkSoft,
                                      ),
                                ),
                              ],
                            ),
                          ),
                          if (isSelected)
                            const Icon(
                              Icons.check_circle_rounded,
                              color: AppColors.primaryGreen,
                              size: 20,
                            ),
                        ],
                      ),
                    ),
                  );
                }),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _changeModalVideoQuality(String newQuality) async {
    if (_controller == null || _activeBaseStreamUrl == null) return;
    final previousQuality = _selectedQuality;
    final currentPosition = _controller!.value.position;
    final wasPlaying = _controller!.value.isPlaying;

    setState(() {
      _selectedQuality = newQuality;
      _isLoading = true;
    });

    try {
      final targetUrl = resolveQualityStreamUrl(
        _activeBaseStreamUrl!,
        newQuality,
      );
      final isBunny =
          targetUrl.contains('b-cdn.net') ||
          targetUrl.contains('bunny') ||
          targetUrl.contains('mediadelivery.net');
      Map<String, String> headers = {};
      final isBackendHost =
          targetUrl.contains('iagrow.zappcode.in') ||
          targetUrl.contains('localhost') ||
          targetUrl.contains('127.0.0.1') ||
          targetUrl.contains('10.0.2.2');
      if (widget.token != null && isBackendHost) {
        headers['Authorization'] = 'Bearer ${widget.token}';
      }
      if (isBunny) {
        headers['Referer'] = 'https://iframe.mediadelivery.net/';
        headers['User-Agent'] =
            'Mozilla/5.0 (Linux; Android 10; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';
      }

      VideoPlayerController newController = VideoPlayerController.networkUrl(
        Uri.parse(targetUrl),
        httpHeaders: headers,
      );

      try {
        await newController.initialize().timeout(
          const Duration(seconds: 12),
          onTimeout: () => throw Exception('Quality switch timed out'),
        );
      } catch (err) {
        debugPrint(
          '⚠️ [PreviewModal] Quality stream failed with headers, retrying without: $err',
        );
        await newController.dispose();
        newController = VideoPlayerController.networkUrl(Uri.parse(targetUrl));
        await newController.initialize().timeout(
          const Duration(seconds: 12),
          onTimeout: () => throw Exception('Quality switch timed out on retry'),
        );
      }

      _controller?.removeListener(_onVideoPlayerTick);
      final oldPlayer = _controller;
      final oldChewie = _chewieController;

      _controller = newController;
      if (currentPosition > Duration.zero) {
        await _controller!.seekTo(currentPosition);
      }
      _controller!.addListener(_onVideoPlayerTick);

      _chewieController = ChewieController(
        videoPlayerController: _controller!,
        autoPlay: wasPlaying,
        looping: false,
        allowFullScreen: true,
        allowMuting: true,
        showControls: true,
        showOptions: true,
        additionalOptions: (context) {
          return [
            OptionItem(
              onTap: (ctx) {
                Navigator.of(ctx).pop();
                _showModalQualitySelectionSheet(context);
              },
              iconData: Icons.tune_rounded,
              title: 'Quality',
              subtitle: _selectedQuality,
            ),
          ];
        },
        materialProgressColors: ChewieProgressColors(
          playedColor: AppColors.primaryGreen,
          handleColor: AppColors.primaryGreen,
          backgroundColor: AppColors.lineLight,
          bufferedColor: AppColors.canopyStart,
        ),
      );

      oldChewie?.dispose();
      await oldPlayer?.dispose();

      if (wasPlaying) {
        await _controller!.play();
      }

      if (mounted) {
        setState(() {
          _isLoading = false;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Video quality changed to $newQuality'),
            duration: const Duration(seconds: 2),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      debugPrint('❌ [PreviewModal] Failed to change video quality: $e');
      if (mounted) {
        setState(() {
          _selectedQuality = previousQuality;
          _isLoading = false;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Could not switch quality ($e)'),
            backgroundColor: AppColors.error,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  @override
  void dispose() {
    _controller?.removeListener(_onVideoPlayerTick);
    _chewieController?.dispose();
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isFree =
        widget.course.price == null ||
        widget.course.price == '0' ||
        widget.course.price == '0.00';
    final priceText = isFree
        ? tr(ref, 'Free')
        : '₹${formatNum(ref, widget.course.price)}';

    return Container(
      decoration: BoxDecoration(
        color: isDark ? AppColors.cardDark : Colors.white,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
      ),
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom + 16,
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Drag handle
            Center(
              child: Container(
                margin: const EdgeInsets.only(top: 10, bottom: 8),
                width: 38,
                height: 4,
                decoration: BoxDecoration(
                  color: Colors.grey.withValues(alpha: 0.3),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            // Header
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.primaryGreen.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(
                        color: AppColors.primaryGreen.withValues(alpha: 0.4),
                      ),
                    ),
                    child: const Text(
                      'FREE PREVIEW',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.bold,
                        color: AppColors.primaryGreen,
                        letterSpacing: 0.5,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      widget.lecture.title,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.bold,
                        color: isDark ? Colors.white : Colors.black87,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close_rounded),
                    onPressed: () => Navigator.of(context).pop(),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ],
              ),
            ),
            // Video Player Area
            AspectRatio(
              aspectRatio: 16 / 9,
              child: Container(
                color: Colors.black,
                child: _isLoading
                    ? const Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            CircularProgressIndicator(
                              color: AppColors.primaryGreen,
                            ),
                            SizedBox(height: 12),
                            Text(
                              'Loading preview stream...',
                              style: TextStyle(
                                color: Colors.white70,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      )
                    : _error != null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.error_outline,
                                color: Colors.orange,
                                size: 36,
                              ),
                              const SizedBox(height: 8),
                              Text(
                                _error!,
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 12,
                                ),
                                textAlign: TextAlign.center,
                              ),
                              const SizedBox(height: 10),
                              ElevatedButton.icon(
                                onPressed: _startPreview,
                                icon: const Icon(Icons.refresh, size: 16),
                                label: const Text('Retry'),
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: AppColors.primaryGreen,
                                  foregroundColor: Colors.white,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 16,
                                    vertical: 8,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                    : _chewieController != null &&
                          _chewieController!
                              .videoPlayerController
                              .value
                              .isInitialized
                    ? Stack(
                        children: [
                          Positioned.fill(
                            child: Chewie(controller: _chewieController!),
                          ),
                          if (_previewLimitReached)
                            Positioned.fill(
                              child: Container(
                                color: Colors.black.withValues(alpha: 0.88),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 24,
                                ),
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.all(10),
                                      decoration: BoxDecoration(
                                        color: AppColors.primaryGreen
                                            .withValues(alpha: 0.2),
                                        shape: BoxShape.circle,
                                      ),
                                      child: const Icon(
                                        Icons.lock_outline_rounded,
                                        color: AppColors.primaryGreen,
                                        size: 28,
                                      ),
                                    ),
                                    const SizedBox(height: 10),
                                    const Text(
                                      'Preview Time Limit Reached',
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 15,
                                        fontWeight: FontWeight.bold,
                                      ),
                                      textAlign: TextAlign.center,
                                    ),
                                    const SizedBox(height: 6),
                                    const Text(
                                      'Enjoying this lecture? Enroll now to unlock all lectures and the full video content.',
                                      style: TextStyle(
                                        color: Colors.white70,
                                        fontSize: 11.5,
                                      ),
                                      textAlign: TextAlign.center,
                                    ),
                                    const SizedBox(height: 12),
                                    Wrap(
                                      spacing: 10,
                                      runSpacing: 8,
                                      alignment: WrapAlignment.center,
                                      children: [
                                        OutlinedButton.icon(
                                          style: OutlinedButton.styleFrom(
                                            foregroundColor: Colors.white70,
                                            side: const BorderSide(
                                              color: Colors.white38,
                                            ),
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 12,
                                              vertical: 6,
                                            ),
                                          ),
                                          onPressed: _replaySample,
                                          icon: const Icon(
                                            Icons.replay_rounded,
                                            size: 14,
                                          ),
                                          label: const Text(
                                            'Replay Sample',
                                            style: TextStyle(fontSize: 11),
                                          ),
                                        ),
                                        if (widget.showEnrollButton)
                                          ElevatedButton.icon(
                                            style: ElevatedButton.styleFrom(
                                              backgroundColor:
                                                  AppColors.primaryGreen,
                                              foregroundColor: Colors.white,
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 14,
                                                    vertical: 6,
                                                  ),
                                            ),
                                            onPressed: widget.onEnroll,
                                            icon: const Icon(
                                              Icons.shopping_bag_outlined,
                                              size: 14,
                                            ),
                                            label: const Text(
                                              'Enroll Now',
                                              style: TextStyle(
                                                fontSize: 11,
                                                fontWeight: FontWeight.bold,
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ),
                        ],
                      )
                    : const SizedBox.shrink(),
              ),
            ),
            // Course info & CTA
            Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.course.title,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: isDark ? Colors.white : Colors.black87,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${tr(ref, 'Price:')} $priceText',
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.bold,
                            color: AppColors.primaryGreen,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (widget.showEnrollButton) ...[
                    const SizedBox(width: 12),
                    ElevatedButton(
                      onPressed: widget.onEnroll,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.primaryGreen,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 18,
                          vertical: 12,
                        ),
                      ),
                      child: Text(
                        tr(ref, 'Enroll Now'),
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
