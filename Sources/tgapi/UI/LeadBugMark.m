#import "LeadBugMark.h"
#import "Headers.h"
#import "LeadMenu.h"
#import "../Headers.h"
#import <OSLog/OSLog.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <stdatomic.h>

static const NSInteger kKeptMarks = 20;
static const CGFloat kButtonSide = 58.0;
static const CGFloat kIconSide = 40.0;
static const CGFloat kEdgeGap = 6.0;
static const NSTimeInterval kRestAfter = 3.0;
static const CGFloat kRestAlpha = 0.4;
static const CGFloat kToastAboveBottom = 112.0;

static id sWindowObserver = nil;
static atomic_int sCachedMarkCount = -1;
static atomic_ulong sMarksEpoch = 0;

@interface LeadBugMarkButton : UIView
@property (nonatomic) NSInteger side;
@property (nonatomic) CGFloat share;
@property (nonatomic, readonly) BOOL dragging;
- (void)settleOn:(NSInteger)side height:(CGFloat)share animated:(BOOL)animated;
@end

@interface LeadBugMarkWindow : UIWindow
@property (nonatomic, strong, readonly) LeadBugMarkButton *button;
@end

@interface LeadBugMarkRoot : UIViewController
@end

static LeadBugMarkWindow *sMarkWindow = nil;
static __weak UIView *sToastBadge = nil;

static dispatch_queue_t markFileQueue(void) {
  static dispatch_queue_t queue;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    queue = dispatch_queue_create("com.lead.bugmark.files", DISPATCH_QUEUE_SERIAL);
  });
  return queue;
}

static NSString *markDirectory(void) {
  NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
  return [caches ?: NSTemporaryDirectory() stringByAppendingPathComponent:@"Lead/Marks"];
}

static NSString *markPath(NSInteger number, NSString *ext) {
  return [markDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"mark-%ld.%@", (long)number, ext]];
}

static NSString *countPath(void) {
  return [markDirectory() stringByAppendingPathComponent:@"bugmark-count.txt"];
}

static NSString *spotPath(void) {
  return [markDirectory() stringByAppendingPathComponent:@"bugmark-spot.txt"];
}

static NSArray<NSURL *> *keptMarkFiles(void) {
  NSString *dir = markDirectory();
  NSArray<NSString *> *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil] ?: @[];
  NSMutableArray<NSString *> *names = [NSMutableArray array];
  NSMutableSet<NSNumber *> *markNumbers = [NSMutableSet set];
  for (NSString *name in items) {
    if ([name hasPrefix:@"mark-"]) {
      [names addObject:name];
      NSInteger n = [name substringFromIndex:5].integerValue;
      if (n > 0) [markNumbers addObject:@(n)];
    }
  }
  [names sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
    NSInteger na = [a substringFromIndex:5].integerValue;
    NSInteger nb = [b substringFromIndex:5].integerValue;
    if (na != nb) return na < nb ? NSOrderedAscending : NSOrderedDescending;
    return [a compare:b];
  }];
  NSMutableArray<NSURL *> *urls = [NSMutableArray arrayWithCapacity:names.count];
  for (NSString *name in names) {
    [urls addObject:[NSURL fileURLWithPath:[dir stringByAppendingPathComponent:name]]];
  }
  atomic_store(&sCachedMarkCount, (int)markNumbers.count);
  return urls;
}

NSUInteger LeadBugMarkCountOnDisk(void) {
  int cached = atomic_load(&sCachedMarkCount);
  if (cached >= 0) return (NSUInteger)cached;
  keptMarkFiles();
  cached = atomic_load(&sCachedMarkCount);
  return cached > 0 ? (NSUInteger)cached : 0;
}

static BOOL takesMarkWindow(UIWindow *window) {
  NSString *name = NSStringFromClass(window.class);
  return ![name hasPrefix:@"UIRemoteKeyboard"] && ![name hasPrefix:@"UITextEffects"];
}

static UIWindowScene *activeWindowScene(void) {
  UIWindowScene *found = nil;
  for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
    if (![scene isKindOfClass:[UIWindowScene class]]) continue;
    if (!found || scene.activationState == UISceneActivationStateForegroundActive) {
      found = (UIWindowScene *)scene;
    }
  }
  return found;
}

static UIWindow *markedAppWindow(UIWindowScene *scene) {
  UIWindow *key = nil;
  for (UIWindow *window in scene.windows) {
    if (window.isKeyWindow && ![window isKindOfClass:NSClassFromString(@"LeadBugMarkWindow")]) {
      key = window;
      break;
    }
  }
  if (key && takesMarkWindow(key)) return key;
  UIWindow *top = nil;
  for (UIWindow *window in scene.windows) {
    if (window.hidden || [window isKindOfClass:NSClassFromString(@"LeadBugMarkWindow")] || !takesMarkWindow(window)) continue;
    if (!top || window.windowLevel >= top.windowLevel) top = window;
  }
  return top;
}

#pragma mark - Screenshot & visible view tree

static UIImage *captureScreenshot(UIWindowScene *scene) {
  if (!scene) return nil;
  NSArray<UIWindow *> *windows = [scene.windows sortedArrayUsingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
    if (a.windowLevel < b.windowLevel) return NSOrderedAscending;
    if (a.windowLevel > b.windowLevel) return NSOrderedDescending;
    return NSOrderedSame;
  }];
  CGRect bounds = scene.coordinateSpace.bounds;
  UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithBounds:bounds format:[UIGraphicsImageRendererFormat preferredFormat]];
  __block NSUInteger drawn = 0, failed = 0;
  UIImage *image = [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *context) {
    [UIColor.blackColor setFill];
    UIRectFill(bounds);
    for (UIWindow *window in windows) {
      if (window.hidden || window.alpha <= 0 || [window isKindOfClass:NSClassFromString(@"LeadBugMarkWindow")]) continue;
      if ([window drawViewHierarchyInRect:window.frame afterScreenUpdates:NO]) drawn++;
      else failed++;
    }
  }];
  if (failed > 0) {
    LeadMarkLog([NSString stringWithFormat:@"screenshot: %lu windows drawn, %lu failed", (unsigned long)drawn, (unsigned long)failed]);
  }
  return image;
}

static NSString *cutLine(NSString *text) {
  text = [[text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "];
  if (text.length <= 40) return text;
  NSRange keep = [text rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 40)];
  return [[text substringWithRange:keep] stringByAppendingString:@"…"];
}

static void appendVisibleView(UIView *view, UIWindow *window, CGRect visible, NSUInteger depth, NSMutableString *out) {
  if (view.hidden || view.alpha < 0.01) return;
  CGRect frame = (view == window) ? window.bounds : [view convertRect:view.bounds toView:window];
  BOOL shows = frame.size.width > 0 && frame.size.height > 0 && CGRectIntersectsRect(frame, visible);
  if (!shows && view.clipsToBounds) return;
  if (view.clipsToBounds) visible = CGRectIntersection(visible, frame);
  NSUInteger below = depth;
  if (shows) {
    NSMutableString *line = [NSMutableString stringWithFormat:@"%*s%@ (%.0f %.0f; %.0f %.0f)",
                             (int)(depth * 2), "", NSStringFromClass(view.class),
                             frame.origin.x, frame.origin.y, frame.size.width, frame.size.height];
    if (view.alpha < 1.0) [line appendFormat:@" a=%.2f", view.alpha];
    if (view.accessibilityIdentifier.length) [line appendFormat:@" id=%@", cutLine(view.accessibilityIdentifier)];
    if ([view isKindOfClass:[UIScrollView class]]) {
      UIScrollView *scroll = (UIScrollView *)view;
      [line appendFormat:@" scroll=%.0f/%.0f inset t%.0f b%.0f adjusted t%.0f b%.0f safe t%.0f b%.0f",
       scroll.contentOffset.y, scroll.contentSize.height,
       scroll.contentInset.top, scroll.contentInset.bottom,
       scroll.adjustedContentInset.top, scroll.adjustedContentInset.bottom,
       scroll.safeAreaInsets.top, scroll.safeAreaInsets.bottom];
    }
    NSString *text = nil;
    if ([view isKindOfClass:[UILabel class]]) {
      text = ((UILabel *)view).text;
    } else if ([view isKindOfClass:[UITextField class]]) {
      text = ((UITextField *)view).secureTextEntry ? nil : ((UITextField *)view).text;
    } else if (![view isKindOfClass:[UITextView class]] && ([view isKindOfClass:[UIControl class]] || view.isAccessibilityElement)) {
      text = view.accessibilityLabel;
    }
    if (text.length) [line appendFormat:@" \"%@\"", cutLine(text)];
    [out appendString:line];
    [out appendString:@"\n"];
    below = depth + 1;
  }
  for (UIView *sub in view.subviews) {
    appendVisibleView(sub, window, visible, below, out);
  }
}

@interface UIViewController (LeadBugMarkHierarchy)
- (NSString *)_printHierarchy;
@end

static NSString *captureVisibleScreenTree(void) {
  NSMutableString *out = [NSMutableString string];
  UIViewController *root = nil;
  for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
    if (![scene isKindOfClass:[UIWindowScene class]]) continue;
    for (UIWindow *window in ((UIWindowScene *)scene).windows) {
      NSString *name = NSStringFromClass(window.class);
      if (window.hidden || window.alpha < 0.01 || [name hasPrefix:@"LeadBugMark"]) continue;
      if (!root || window.isKeyWindow) root = window.rootViewController;
      [out appendFormat:@"== window %@ level %.0f\n", window.class, window.windowLevel];
      appendVisibleView(window, window, window.bounds, 0, out);
    }
  }
  if ([root respondsToSelector:@selector(_printHierarchy)]) {
    @try {
      NSString *hierarchy = [root _printHierarchy];
      if (hierarchy.length) [out appendFormat:@"== view controllers\n%@\n", hierarchy];
    } @catch (__unused NSException *e) {}
  }
  [out appendString:@"== mod\n"];
  [out appendFormat:@"%@\n", LeadDiagStateLine() ?: @""];
  [out appendFormat:@"%@\n", LeadDiagSignLine() ?: @""];
  [out appendFormat:@"perfCounters %@\n", [TLParser perfCountersSummary] ?: @""];
  return out;
}

#pragma mark - Process log capture (OSLogStore + Lead memory ring)

static void reverseMutableArray(NSMutableArray *arr) {
  NSUInteger count = arr.count;
  if (count < 2) return;
  NSUInteger i = 0, j = count - 1;
  while (i < j) {
    [arr exchangeObjectAtIndex:i++ withObjectAtIndex:j--];
  }
}

static NSString *captureMarkLog(NSDate *until, NSTimeInterval seconds, NSUInteger limit) {
  static const NSUInteger kMaxScanEntries = 25000;
  static const CFTimeInterval kMaxScanSeconds = 4.0;
  CFTimeInterval t0 = CACurrentMediaTime();

  NSDate *since = [until dateByAddingTimeInterval:-seconds];
  NSDate *sinceGrace = [since dateByAddingTimeInterval:-5.0];
  NSDateFormatter *clock = [NSDateFormatter new];
  clock.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
  clock.dateFormat = @"HH:mm:ss.SSS";
  NSString *process = NSProcessInfo.processInfo.processName ?: @"Swiftgram";
  NSString *(^fmtLine)(NSString *, NSDate *, NSString *, NSString *) = ^(NSString *level, NSDate *date, NSString *sender, NSString *text) {
    NSString *clean = [[text ?: @"" stringByReplacingOccurrencesOfString:@"\n" withString:@" "]
                       stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
    return [NSString stringWithFormat:@"%@\t%@\t%@(%@)\t%@", level, [clock stringFromDate:date], process, sender ?: @"?", clean];
  };

  static BOOL sLaunchGiven = NO;
  NSMutableArray<NSString *> *launch = [NSMutableArray array];
  if (!sLaunchGiven) {
    sLaunchGiven = YES;
    for (NSDictionary *item in LeadDiagLaunchLines()) {
      NSDate *date = [NSDate dateWithTimeIntervalSince1970:[item[@"t"] doubleValue]];
      NSString *text = item[@"text"];
      if ([date compare:since] != NSOrderedAscending || !text.length) continue;
      [launch addObject:fmtLine(@"default", date, @"Lead.dylib", text)];
    }
  }

  NSMutableArray<NSString *> *out = [NSMutableArray array];
  NSMutableArray<NSDate *> *outDates = [NSMutableArray array];
  NSMutableArray<NSString *> *mine = [NSMutableArray array];
  NSMutableArray<NSDate *> *mineDates = [NSMutableArray array];
  NSUInteger readCount = 0;
  NSDate *first = nil, *last = nil;
  NSError *error = nil;
  BOOL hasStore = NO;
  NSString *stopReason = @"eof";

  if (@available(iOS 15.0, *)) {
    @autoreleasepool {
      OSLogStore *store = [OSLogStore storeWithScope:OSLogStoreCurrentProcessIdentifier error:&error];
      hasStore = (store != nil);
      // Iterate backward from the latest entry: iOS OSLogStore(CurrentProcessIdentifier)
      // ignores positionWithDate: on forward scans and walked 500k entries (+600 MB RSS).
      OSLogEnumerator *entries = store ? [store entriesEnumeratorWithOptions:OSLogEnumeratorReverse position:nil predicate:nil error:&error] : nil;
      for (OSLogEntry *entry in entries) @autoreleasepool {
        if (![entry isKindOfClass:[OSLogEntryLog class]]) continue;
        OSLogEntryLog *log = (OSLogEntryLog *)entry;
        readCount++;
        NSDate *date = log.date;
        if (!date) continue;

        if (readCount == 1 && [date compare:sinceGrace] == NSOrderedAscending) {
          stopReason = @"reverse-ignored";
          break;
        }
        if ([date compare:sinceGrace] == NSOrderedAscending) {
          stopReason = @"window";
          break;
        }
        if (!first || [date compare:first] == NSOrderedAscending) first = date;
        if (!last || [date compare:last] == NSOrderedDescending) last = date;

        if ([date compare:since] != NSOrderedAscending) {
          NSString *level = log.level == OSLogEntryLogLevelError ? @"error"
                          : log.level == OSLogEntryLogLevelFault ? @"fault"
                          : log.level == OSLogEntryLogLevelInfo ? @"info"
                          : log.level == OSLogEntryLogLevelDebug ? @"debug" : @"default";
          NSString *text = log.composedMessage ?: @"";
          if ([text containsString:@"[Lead]"] || [text containsString:@"[LeadDiag"]) {
            if (mine.count < 2000) {
              [mine addObject:fmtLine(level, date, log.sender, text)];
              [mineDates addObject:date];
            }
          } else {
            [out addObject:fmtLine(level, date, log.sender, text)];
            [outDates addObject:date];
            if (out.count >= limit) {
              stopReason = @"limit";
              break;
            }
          }
        }

        if (readCount >= kMaxScanEntries) {
          stopReason = @"cap";
          break;
        }
        if ((readCount & 255) == 0 && (CACurrentMediaTime() - t0) >= kMaxScanSeconds) {
          stopReason = @"timeout";
          break;
        }
      }
    }
  }

  if (outDates.count >= 2 && [outDates.firstObject compare:outDates.lastObject] == NSOrderedDescending) {
    reverseMutableArray(out);
    reverseMutableArray(outDates);
  }
  if (mineDates.count >= 2 && [mineDates.firstObject compare:mineDates.lastObject] == NSOrderedDescending) {
    reverseMutableArray(mine);
    reverseMutableArray(mineDates);
  }

  NSUInteger kept = out.count;
  NSUInteger launched = launch.count;

  if (mine.count) {
    NSMutableArray<NSString *> *merged = [NSMutableArray arrayWithCapacity:out.count + mine.count];
    NSUInteger i = 0, j = 0;
    while (i < out.count || j < mine.count) {
      BOOL takeMine = j < mine.count && (i >= out.count || [mineDates[j] compare:outDates[i]] != NSOrderedDescending);
      [merged addObject:takeMine ? mine[j++] : out[i++]];
    }
    out = merged;
  }
  if (launch.count) {
    out = [[launch arrayByAddingObjectsFromArray:out] mutableCopy];
  }

  NSDate *after = (last && [last compare:since] == NSOrderedDescending) ? last : since;
  NSUInteger own = 0;
  for (NSDictionary *item in LeadDiagRecentLines()) {
    NSDate *date = [NSDate dateWithTimeIntervalSince1970:[item[@"t"] doubleValue]];
    NSString *text = item[@"text"];
    if ([date compare:after] != NSOrderedDescending || !text.length) continue;
    [out addObject:fmtLine(@"default", date, @"Lead.dylib", text)];
    own++;
  }

  double elapsedMs = (CACurrentMediaTime() - t0) * 1000.0;
  NSString *summary = [NSString stringWithFormat:@"log read: %lu entries in %.0fms (%@) from %@ to %@, for %@ back from %@, kept %lu and Lead's %lu, %lu from memory after %@, %lu launch%@%@",
                       (unsigned long)readCount,
                       elapsedMs,
                       stopReason,
                       first ? [clock stringFromDate:first] : @"-",
                       last ? [clock stringFromDate:last] : @"-",
                       [clock stringFromDate:since],
                       [clock stringFromDate:until],
                       (unsigned long)kept,
                       (unsigned long)mine.count,
                       (unsigned long)own,
                       [clock stringFromDate:after],
                       (unsigned long)launched,
                       hasStore ? @"" : @", no store",
                       error ? [@", error " stringByAppendingString:error.localizedDescription] : @""];
  LeadMarkLog(summary);
  [out addObject:fmtLine(@"default", [NSDate date], @"Lead.dylib", [@"[Lead] [LeadDiag:mark] " stringByAppendingString:summary])];
  return [[out componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
}

#pragma mark - Flag icon & Toast

static UIImage *flagCircleImage(CGFloat side) {
  UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)];
  UIImage *image = [renderer imageWithActions:^(__unused UIGraphicsImageRendererContext *context) {
    CGFloat u = side / 24.0;
    UIBezierPath *path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(2 * u, 2 * u, 20 * u, 20 * u)];
    CGPoint flag[] = {{18, 15}, {13, 15}, {12, 13}, {9.5, 13}, {9.5, 18}, {8, 18}, {8, 7}, {14, 7}, {15, 9}, {18, 9}};
    [path moveToPoint:CGPointMake(flag[0].x * u, flag[0].y * u)];
    for (NSUInteger i = 1; i < sizeof(flag) / sizeof(flag[0]); i++) {
      [path addLineToPoint:CGPointMake(flag[i].x * u, flag[i].y * u)];
    }
    [path closePath];
    path.usesEvenOddFillRule = YES;
    [UIColor.blackColor setFill];
    [path fill];
  }];
  return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

static void saveComment(NSInteger number, NSString *text, unsigned long epoch) {
  text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  if (!text.length || epoch != atomic_load(&sMarksEpoch)) return;
  NSString *singleLine = [[text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "];
  LeadMarkLog([NSString stringWithFormat:@"%ld comment: %@", (long)number, singleLine]);
  dispatch_async(markFileQueue(), ^{
    if (epoch != atomic_load(&sMarksEpoch)) return;
    if (![[NSFileManager defaultManager] fileExistsAtPath:markPath(number, @"jpg")]) return;
    [text writeToFile:markPath(number, @"comment.txt") atomically:YES encoding:NSUTF8StringEncoding error:nil];
  });
}

static void askComment(UIWindowScene *scene, NSInteger number) {
  UIViewController *top = markedAppWindow(scene).rootViewController;
  while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) {
    top = top.presentedViewController;
  }
  if (!top) return;
  NSString *title = [NSString stringWithFormat:LeadL(@"UI_BUGMARK_COMMENT_TITLE"), (long)number];
  UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                 message:LeadL(@"UI_BUGMARK_COMMENT_MESSAGE")
                                                          preferredStyle:UIAlertControllerStyleAlert];
  [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
    field.placeholder = LeadL(@"UI_BUGMARK_COMMENT");
    field.autocapitalizationType = UITextAutocapitalizationTypeSentences;
  }];
  __weak UIAlertController *weakAlert = alert;
  unsigned long epoch = atomic_load(&sMarksEpoch);
  [alert addAction:[UIAlertAction actionWithTitle:LeadL(@"CANCEL") style:UIAlertActionStyleCancel handler:nil]];
  [alert addAction:[UIAlertAction actionWithTitle:LeadL(@"UI_SAVE") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
    saveComment(number, weakAlert.textFields.firstObject.text, epoch);
  }]];
  [top presentViewController:alert animated:YES completion:nil];
}

static void hideToastBadge(UIView *badge, NSArray<UIVisualEffectView *> *glasses, NSArray<UIView *> *content) {
  if (!badge.superview || !badge.userInteractionEnabled) return;
  badge.userInteractionEnabled = NO;
  [UIView animateWithDuration:0.3 animations:^{
    for (UIVisualEffectView *glass in glasses) glass.effect = nil;
    for (UIView *view in content) view.alpha = 0;
  } completion:^(__unused BOOL done) {
    [badge removeFromSuperview];
  }];
}

static UIVisualEffectView *makeCapsule(UIView *toast, UIView *content, CGFloat x, CGSize size) {
  UIVisualEffectView *glass = [[UIVisualEffectView alloc] initWithEffect:nil];
  glass.frame = CGRectMake(x, 0, size.width, size.height);
  glass.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  glass.layer.cornerRadius = size.height / 2.0;
  glass.layer.cornerCurve = kCACornerCurveContinuous;
  glass.clipsToBounds = YES;
  glass.layer.borderWidth = 0.5;
  glass.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.16].CGColor;
  content.center = CGPointMake(size.width / 2.0, size.height / 2.0);
  content.alpha = 0;
  [glass.contentView addSubview:content];
  [toast addSubview:glass];
  return glass;
}

static void showToastBadge(UIWindow *window, NSInteger number) {
  [sToastBadge removeFromSuperview];
  UIFont *font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];

  UILabel *label = [UILabel new];
  label.text = [NSString stringWithFormat:LeadL(@"UI_BUGMARK_BADGE"), (long)number];
  label.textColor = UIColor.whiteColor;
  label.font = font;
  [label sizeToFit];

  UIButton *comment = [UIButton buttonWithType:UIButtonTypeSystem];
  UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightSemibold];
  UIImage *bubble = [UIImage systemImageNamed:@"text.bubble" withConfiguration:symCfg];
  [comment setImage:bubble forState:UIControlStateNormal];
  [comment setTitle:[@" " stringByAppendingString:LeadL(@"UI_BUGMARK_COMMENT")] forState:UIControlStateNormal];
  comment.titleLabel.font = font;
  comment.tintColor = UIColor.whiteColor;
  [comment setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
  [comment sizeToFit];

  CGFloat gap = 8.0, side = 16.0, height = 40.0;
  CGSize markSize = CGSizeMake(side + label.bounds.size.width + side, height);
  CGSize commentSize = CGSizeMake(side + comment.bounds.size.width + side, height);
  comment.bounds = CGRectMake(0, 0, commentSize.width, commentSize.height);
  CGFloat width = markSize.width + gap + commentSize.width;
  CGFloat bottom = window.bounds.size.height - MAX(window.safeAreaInsets.bottom, 0) - kToastAboveBottom;

  UIView *badge = [[UIView alloc] initWithFrame:CGRectMake((window.bounds.size.width - width) / 2.0, bottom - height, width, height)];
  badge.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  UIVisualEffectView *markGlass = makeCapsule(badge, label, 0, markSize);
  UIVisualEffectView *commentGlass = makeCapsule(badge, comment, markSize.width + gap, commentSize);
  [window addSubview:badge];
  sToastBadge = badge;

  UIWindowScene *scene = window.windowScene;
  __weak UIView *weakBadge = badge;
  __weak UIVisualEffectView *weakMarkGlass = markGlass;
  __weak UIVisualEffectView *weakCommentGlass = commentGlass;
  __weak UILabel *weakLabel = label;
  __weak UIButton *weakComment = comment;
  void (^hide)(void) = ^{
    UIVisualEffectView *a = weakMarkGlass, *b = weakCommentGlass;
    UILabel *l = weakLabel;
    UIButton *c = weakComment;
    if (a && b && l && c) hideToastBadge(weakBadge, @[ a, b ], @[ l, c ]);
  };
  [comment addAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
    LeadMarkLog([NSString stringWithFormat:@"%ld comment asked", (long)number]);
    hide();
    askComment(scene, number);
  }] forControlEvents:UIControlEventTouchUpInside];

  UIBlurEffect *blur = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
  [UIView animateWithDuration:0.2 delay:0 options:UIViewAnimationOptionAllowUserInteraction animations:^{
    markGlass.effect = blur;
    commentGlass.effect = blur;
    label.alpha = 1;
    comment.alpha = 1;
  } completion:nil];

  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)), dispatch_get_main_queue(), hide);
}

#pragma mark - Mark creation

static void makeMark(UIWindowScene *scene) {
  if (!sWindowObserver || !scene) return;
  UIWindow *window = markedAppWindow(scene);

  NSInteger onDisk = [[NSString stringWithContentsOfFile:countPath() encoding:NSUTF8StringEncoding error:nil] integerValue];
  for (NSURL *url in keptMarkFiles()) {
    onDisk = MAX(onDisk, [url.lastPathComponent substringFromIndex:5].integerValue);
  }
  NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
  NSInteger number = MAX([defaults integerForKey:kLeadBugMarkCount], onDisk) + 1;
  [defaults setInteger:number forKey:kLeadBugMarkCount];
  [[NSFileManager defaultManager] createDirectoryAtPath:markDirectory() withIntermediateDirectories:YES attributes:nil error:nil];
  [[NSString stringWithFormat:@"%ld", (long)number] writeToFile:countPath() atomically:YES encoding:NSUTF8StringEncoding error:nil];

  UIViewController *top = window.rootViewController;
  while (top.presentedViewController) top = top.presentedViewController;
  LeadMarkLog([NSString stringWithFormat:@"%ld window %@ top %@",
               (long)number,
               window ? NSStringFromClass(window.class) : @"none",
               top ? NSStringFromClass(top.class) : @"none"]);

  [[[UINotificationFeedbackGenerator alloc] init] notificationOccurred:UINotificationFeedbackTypeSuccess];

  // Capture screenshot & view tree BEFORE showing the toast.
  UIImage *image = captureScreenshot(scene);
  NSString *tree = captureVisibleScreenTree();
  if (sMarkWindow) showToastBadge(sMarkWindow, number);

  unsigned long epoch = atomic_load(&sMarksEpoch);
  dispatch_async(markFileQueue(), ^{
    if (epoch != atomic_load(&sMarksEpoch)) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:markDirectory() withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL shot = image ? [UIImageJPEGRepresentation(image, 0.8) writeToFile:markPath(number, @"jpg") atomically:YES] : NO;
    BOOL saved = [tree writeToFile:markPath(number, @"txt") atomically:YES encoding:NSUTF8StringEncoding error:nil];
    for (NSURL *url in keptMarkFiles()) {
      if ([url.lastPathComponent substringFromIndex:5].integerValue <= number - kKeptMarks) {
        [fm removeItemAtURL:url error:nil];
      }
    }
    keptMarkFiles();
    // Wait briefly so os_log flushes the mark line to OSLogStore before reading.
    [NSThread sleepForTimeInterval:1.0];
    NSString *log = captureMarkLog([NSDate date], 120.0, 6000);
    BOOL logged = NO;
    if (epoch == atomic_load(&sMarksEpoch)) {
      logged = [log writeToFile:markPath(number, @"log") atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    unsigned long long shotKB = [[fm attributesOfItemAtPath:markPath(number, @"jpg") error:nil] fileSize] / 1024ULL;
    unsigned long long treeKB = [[fm attributesOfItemAtPath:markPath(number, @"txt") error:nil] fileSize] / 1024ULL;
    unsigned long long logKB = [[fm attributesOfItemAtPath:markPath(number, @"log") error:nil] fileSize] / 1024ULL;
    LeadMarkLog([NSString stringWithFormat:@"%ld saved: screenshot %d %llu KB %.0fx%.0f@%.0f, tree %d %llu KB, log %d %llu KB",
                 (long)number, shot ? 1 : 0, shotKB, image.size.width, image.size.height, image.scale,
                 saved ? 1 : 0, treeKB, logged ? 1 : 0, logKB]);
    dispatch_async(dispatch_get_main_queue(), ^{
      [[NSNotificationCenter defaultCenter] postNotificationName:LeadSettingsDidChangeNotification object:kLeadBugMark];
    });
  });
}

#pragma mark - Floating button & window

@implementation LeadBugMarkButton {
  UIImageView *_icon;
  CGPoint _grab;
}

- (instancetype)initWithFrame:(CGRect)frame {
  if (!(self = [super initWithFrame:frame])) return nil;
  self.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.62];
  self.layer.cornerRadius = 16;
  self.layer.cornerCurve = kCACornerCurveContinuous;
  self.layer.borderWidth = 1;
  self.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.14].CGColor;
  self.layer.shadowColor = UIColor.blackColor.CGColor;
  self.layer.shadowOpacity = 0.3;
  self.layer.shadowRadius = 8;
  self.layer.shadowOffset = CGSizeMake(0, 3);

  _icon = [[UIImageView alloc] initWithImage:flagCircleImage(kIconSide)];
  _icon.tintColor = [UIColor colorWithWhite:1 alpha:0.92];
  _icon.frame = CGRectMake((kButtonSide - kIconSide) / 2.0, (kButtonSide - kIconSide) / 2.0, kIconSide, kIconSide);
  [self addSubview:_icon];

  UITapGestureRecognizer *twice = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tappedTwice:)];
  twice.numberOfTapsRequired = 2;
  [self addGestureRecognizer:twice];

  UIPanGestureRecognizer *drag = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragged:)];
  [self addGestureRecognizer:drag];

  UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(held:)];
  hold.minimumPressDuration = 0.5;
  [self addGestureRecognizer:hold];

  self.isAccessibilityElement = YES;
  self.accessibilityLabel = LeadL(@"UI_BUGMARK_TITLE");
  self.accessibilityTraits = UIAccessibilityTraitButton;
  self.alpha = kRestAlpha;
  return self;
}

- (void)wake {
  [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(rest) object:nil];
  if (self.alpha < 1.0) {
    [UIView animateWithDuration:0.15 animations:^{ self.alpha = 1.0; }];
  }
  [self performSelector:@selector(rest) withObject:nil afterDelay:kRestAfter];
}

- (void)rest {
  [UIView animateWithDuration:0.4 animations:^{ self.alpha = kRestAlpha; }];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
  [self wake];
  [super touchesBegan:touches withEvent:event];
}

- (void)triggerMark {
  [self wake];
  [UIView animateWithDuration:0.1 animations:^{
    self.transform = CGAffineTransformMakeScale(0.88, 0.88);
  } completion:^(__unused BOOL done) {
    [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.5 initialSpringVelocity:0 options:0 animations:^{
      self.transform = CGAffineTransformIdentity;
    } completion:nil];
  }];
  makeMark(self.window.windowScene);
}

- (void)tappedTwice:(UITapGestureRecognizer *)tap {
  if (tap.state == UIGestureRecognizerStateRecognized) [self triggerMark];
}

- (void)held:(UILongPressGestureRecognizer *)hold {
  if (hold.state != UIGestureRecognizerStateBegan) return;
  [self wake];
  LeadImpactHaptic(UIImpactFeedbackStyleMedium);
  LeadMarkLog(@"flag held: settings");
  LeadBugMarkPresentSettings();
}

- (BOOL)accessibilityActivate {
  [self triggerMark];
  return YES;
}

- (CGRect)room {
  UIView *host = self.superview;
  if (!host) return CGRectZero;
  UIEdgeInsets safe = host.safeAreaInsets;
  CGFloat half = kButtonSide / 2.0 + kEdgeGap;
  CGRect bounds = host.bounds;
  return CGRectMake(safe.left + half, safe.top + half,
                    MAX(0, bounds.size.width - safe.left - safe.right - half * 2.0),
                    MAX(0, bounds.size.height - safe.top - safe.bottom - half * 2.0));
}

- (void)dragged:(UIPanGestureRecognizer *)drag {
  UIView *host = self.superview;
  CGPoint at = [drag locationInView:host];
  switch (drag.state) {
    case UIGestureRecognizerStateBegan:
      _dragging = YES;
      [self wake];
      _grab = CGPointMake(at.x - self.center.x, at.y - self.center.y);
      break;
    case UIGestureRecognizerStateChanged:
      self.center = CGPointMake(at.x - _grab.x, at.y - _grab.y);
      break;
    case UIGestureRecognizerStateEnded:
    case UIGestureRecognizerStateCancelled: {
      _dragging = NO;
      CGPoint velocity = [drag velocityInView:host];
      CGFloat landing = self.center.x + velocity.x * 0.15;
      CGRect room = [self room];
      NSInteger side = landing > CGRectGetMidX(room) ? 1 : 0;
      CGFloat y = self.center.y + velocity.y * 0.1;
      CGFloat share = room.size.height > 0 ? MIN(1.0, MAX(0.0, (y - CGRectGetMinY(room)) / room.size.height)) : 0.5;
      [self settleOn:side height:share animated:YES];
      [self wake];
      NSString *spot = [NSString stringWithFormat:@"%ld %.4f", (long)side, share];
      dispatch_async(markFileQueue(), ^{
        [[NSFileManager defaultManager] createDirectoryAtPath:markDirectory() withIntermediateDirectories:YES attributes:nil error:nil];
        [spot writeToFile:spotPath() atomically:YES encoding:NSUTF8StringEncoding error:nil];
      });
      break;
    }
    default:
      break;
  }
}

- (void)settleOn:(NSInteger)side height:(CGFloat)share animated:(BOOL)animated {
  self.side = side;
  self.share = share;
  CGRect room = [self room];
  CGPoint center = CGPointMake(side ? CGRectGetMaxX(room) : CGRectGetMinX(room), CGRectGetMinY(room) + room.size.height * share);
  if (!animated) {
    self.center = center;
    return;
  }
  [UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.78 initialSpringVelocity:0
                      options:UIViewAnimationOptionAllowUserInteraction animations:^{
    self.center = center;
  } completion:nil];
}

@end

@implementation LeadBugMarkWindow

- (instancetype)initWithWindowScene:(UIWindowScene *)scene {
  if (!(self = [super initWithWindowScene:scene])) return nil;
  self.windowLevel = UIWindowLevelAlert + 1;
  self.backgroundColor = UIColor.clearColor;
  self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  LeadBugMarkRoot *root = [LeadBugMarkRoot new];
  self.rootViewController = root;
  _button = [[LeadBugMarkButton alloc] initWithFrame:CGRectMake(0, 0, kButtonSide, kButtonSide)];
  [root.view addSubview:_button];
  NSArray<NSString *> *spot = [[NSString stringWithContentsOfFile:spotPath() encoding:NSUTF8StringEncoding error:nil]
      componentsSeparatedByString:@" "];
  _button.side = spot.count == 2 ? (spot[0].integerValue ? 1 : 0) : 1;
  _button.share = spot.count == 2 ? MIN(1.0, MAX(0.0, spot[1].doubleValue)) : 0.62;
  return self;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
  UIView *hit = [super hitTest:point withEvent:event];
  return ([hit isDescendantOfView:self.button] || (sToastBadge && hit != sToastBadge && [hit isDescendantOfView:sToastBadge])) ? hit : nil;
}

- (BOOL)canBecomeKeyWindow {
  return NO;
}

- (BOOL)_canAffectStatusBarAppearance {
  return NO;
}

@end

@implementation LeadBugMarkRoot

- (void)loadView {
  UIView *view = [UIView new];
  view.backgroundColor = UIColor.clearColor;
  self.view = view;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
  UIWindow *app = markedAppWindow(self.view.window.windowScene);
  UIViewController *root = app.rootViewController;
  return root ? root.supportedInterfaceOrientations : UIInterfaceOrientationMaskPortrait;
}

- (void)viewDidLayoutSubviews {
  [super viewDidLayoutSubviews];
  LeadBugMarkButton *button = ((LeadBugMarkWindow *)self.view.window).button;
  if (![button isKindOfClass:[LeadBugMarkButton class]] || button.dragging) return;
  [button settleOn:button.side height:button.share animated:NO];
}

@end

#pragma mark - Zip, Reset, Lifecycle

static void showButtonInScene(UIWindowScene *scene) {
  if (!scene) return;
  if (!sMarkWindow) {
    sMarkWindow = [[LeadBugMarkWindow alloc] initWithWindowScene:scene];
  } else if (sMarkWindow.windowScene != scene) {
    sMarkWindow.windowScene = scene;
  }
  if (sMarkWindow.hidden) sMarkWindow.hidden = NO;
}

static void forgetTempZips(void) {
  NSString *tmp = NSTemporaryDirectory();
  NSFileManager *fm = [NSFileManager defaultManager];
  for (NSString *name in [fm contentsOfDirectoryAtPath:tmp error:nil] ?: @[]) {
    if ([name hasPrefix:@"lead-marks-"]) {
      [fm removeItemAtPath:[tmp stringByAppendingPathComponent:name] error:nil];
    }
  }
}

void LeadBugMarkZip(void (^done)(NSURL *zipURL, NSUInteger markCount)) {
  dispatch_async(markFileQueue(), ^{
    forgetTempZips();
    NSArray<NSURL *> *marks = keptMarkFiles();
    NSUInteger count = (NSUInteger)MAX(0, atomic_load(&sCachedMarkCount));
    NSURL *zipURL = nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *perfPath = LeadPerfLogPath();
    BOOL hasPerf = [fm fileExistsAtPath:perfPath] && [[fm attributesOfItemAtPath:perfPath error:nil] fileSize] > 0;
    if (marks.count || hasPerf) {
      NSDateFormatter *fmt = [NSDateFormatter new];
      fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
      fmt.dateFormat = @"yyyyMMdd-HHmmss";
      NSString *name = [@"lead-marks-" stringByAppendingString:[fmt stringFromDate:[NSDate date]]];
      NSURL *folder = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:name isDirectory:YES];
      [fm removeItemAtURL:folder error:nil];
      [fm createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil];
      for (NSURL *url in marks) {
        [fm copyItemAtURL:url toURL:[folder URLByAppendingPathComponent:url.lastPathComponent] error:nil];
      }
      if (hasPerf) {
        [fm copyItemAtPath:perfPath toPath:[folder.path stringByAppendingPathComponent:@"lead_perf.log"] error:nil];
      }
      NSURL *target = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:[name stringByAppendingPathExtension:@"zip"]];
      __block BOOL zipped = NO;
      NSError *error = nil;
      [[NSFileCoordinator new] coordinateReadingItemAtURL:folder options:NSFileCoordinatorReadingForUploading error:&error byAccessor:^(NSURL *made) {
        [fm removeItemAtURL:target error:nil];
        zipped = [fm copyItemAtURL:made toURL:target error:nil];
      }];
      [fm removeItemAtURL:folder error:nil];
      if (zipped) zipURL = target;
      LeadMarkLog([NSString stringWithFormat:@"zipped %lu mark files (perf=%d) ok=%d",
                   (unsigned long)marks.count, hasPerf ? 1 : 0, zipped ? 1 : 0]);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      if (done) done(zipURL, count);
    });
  });
}

void LeadBugMarkReset(void (^done)(NSUInteger deletedFiles)) {
  atomic_fetch_add(&sMarksEpoch, 1);
  atomic_store(&sCachedMarkCount, 0);
  dispatch_async(markFileQueue(), ^{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSUInteger deleted = 0;
    for (NSURL *url in keptMarkFiles()) {
      if ([fm removeItemAtURL:url error:nil]) deleted++;
    }
    forgetTempZips();
    // Keep bugmark-count.txt and kLeadBugMarkCount intact so numbering continues.
    atomic_store(&sCachedMarkCount, 0);
    LeadPerfLogClear();
    [TLParser diagClear];
    NSString *debugLog = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/lead_debug.txt"];
    if ([fm removeItemAtPath:debugLog error:nil]) deleted++;
    dispatch_async(dispatch_get_main_queue(), ^{
      [[NSNotificationCenter defaultCenter] postNotificationName:LeadSettingsDidChangeNotification object:kLeadBugMark];
      if (done) done(deleted);
    });
  });
}

void LeadBugMarkApply(BOOL on) {
  if ([[NSBundle mainBundle].bundlePath hasSuffix:@".appex"]) return;
  if (on == (sWindowObserver != nil)) return;
  if (on) {
    sWindowObserver = [[NSNotificationCenter defaultCenter] addObserverForName:UIWindowDidBecomeVisibleNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
      UIWindow *window = note.object;
      if (![window isKindOfClass:[UIWindow class]] || [window isKindOfClass:[LeadBugMarkWindow class]] || !takesMarkWindow(window)) return;
      showButtonInScene(window.windowScene);
    }];
    if (UIApplication.sharedApplication) {
      showButtonInScene(activeWindowScene());
    }
  } else {
    [[NSNotificationCenter defaultCenter] removeObserver:sWindowObserver];
    sWindowObserver = nil;
    if (sMarkWindow.button) {
      [NSObject cancelPreviousPerformRequestsWithTarget:sMarkWindow.button];
    }
    sMarkWindow.hidden = YES;
    sMarkWindow = nil;
  }
}

void LeadBugMarkPresentSettings(void) {
  UIViewController *root = LeadTopPresenter();
  if (!root) return;
  LeadPageViewController *pageVC = [[LeadPageViewController alloc] initWithPage:LeadBugMarkPage()];
  if ([root isKindOfClass:[LeadNavigationController class]]) {
    UINavigationController *nav = (UINavigationController *)root;
    if ([nav.topViewController.title isEqualToString:LeadL(@"UI_BUGMARK_TITLE")]) return;
    [nav pushViewController:pageVC animated:YES];
    return;
  }
  LeadNavigationController *nav = [[LeadNavigationController alloc] initWithRootViewController:pageVC];
  __weak UIViewController *weakNav = nav;
  pageVC.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose primaryAction:[UIAction actionWithHandler:^(__unused UIAction *action) {
    [weakNav dismissViewControllerAnimated:YES completion:nil];
  }]];
  [root presentViewController:nav animated:YES completion:nil];
}

__attribute__((constructor)) static void LeadBugMarkInit(void) {
  if ([[NSBundle mainBundle].bundlePath hasSuffix:@".appex"]) return;
  if ([[NSUserDefaults standardUserDefaults] boolForKey:kLeadBugMark]) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if ([[NSUserDefaults standardUserDefaults] boolForKey:kLeadBugMark]) {
        LeadBugMarkApply(YES);
      }
    });
  }
}
