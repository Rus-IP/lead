#import "Headers.h"
#import <QuartzCore/QuartzCore.h>
#import <mach/mach.h>
#import <os/lock.h>
#import <os/log.h>
#import <os/proc.h>
#import <stdatomic.h>

static const NSUInteger kLaunchCap = 120;
static const NSUInteger kRecentCap = 1000;
static const unsigned long long kPerfLogLimit = 256 * 1024;

static os_unfair_lock sRingLock = OS_UNFAIR_LOCK_INIT;
static NSMutableArray<NSDictionary *> *sLaunchLines;
static NSMutableArray<NSDictionary *> *sRecentLines;

static atomic_bool sForeground = true;
static _Atomic(const char *) sMainPhase = "none";
static atomic_int sNetActive = 0;

static os_unfair_lock sHotFlagsLock = OS_UNFAIR_LOCK_INIT;
static atomic_bool sHotFlagsDirty = true;
static atomic_uint_fast64_t sHotFlagsBits = 0;

static void ensureHotFlagsObserver(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:NSUserDefaultsDidChangeNotification object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
      atomic_store_explicit(&sHotFlagsDirty, true, memory_order_release);
    }];
    [nc addObserverForName:@"LeadSettingsDidChangeNotification" object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
      atomic_store_explicit(&sHotFlagsDirty, true, memory_order_release);
    }];
  });
}

void LeadHotFlagsInvalidate(void) {
  atomic_store_explicit(&sHotFlagsDirty, true, memory_order_release);
}

uint64_t LeadHotFlags(void) {
  ensureHotFlagsObserver();
  if (!atomic_load_explicit(&sHotFlagsDirty, memory_order_acquire)) {
    return atomic_load_explicit(&sHotFlagsBits, memory_order_relaxed);
  }
  os_unfair_lock_lock(&sHotFlagsLock);
  if (atomic_load_explicit(&sHotFlagsDirty, memory_order_relaxed)) {
    // Clear dirty before reading so any concurrent write during our read re-sets dirty.
    atomic_store_explicit(&sHotFlagsDirty, false, memory_order_release);
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    uint64_t bits = 0;
    if ([d boolForKey:kAntiRevoke])                 bits |= (1ULL << 0);
    if ([d boolForKey:kAntiSelfDestruct])           bits |= (1ULL << 1);
    if ([d boolForKey:kAntiAutoDelete])             bits |= (1ULL << 2);
    if ([d boolForKey:kAntiEdit])                   bits |= (1ULL << 3);
    if ([d boolForKey:kShowIosRestricted])          bits |= (1ULL << 4);
    if ([d boolForKey:kDisableForwardRestriction])  bits |= (1ULL << 5);
    if ([d boolForKey:kHideProxyPromo])             bits |= (1ULL << 6);
    if ([d boolForKey:kDisableAllAds])              bits |= (1ULL << 7);
    if ([d boolForKey:kGhostModeEnabled])           bits |= (1ULL << 8);
    if ([d boolForKey:kGhostKeepVoiceUnread])       bits |= (1ULL << 9);
    if ([d boolForKey:kDownloadStories])            bits |= (1ULL << 10);
    if ([d boolForKey:kHideStories])                bits |= (1ULL << 11);
    if ([d boolForKey:kSaveDeletedStories])         bits |= (1ULL << 12);
    if ([d boolForKey:kVisualStarsEnabled]) {
      id amt = [d objectForKey:kVisualStarsAmount];
      long long val = [amt respondsToSelector:@selector(longLongValue)] ? [amt longLongValue] : (long long)[d integerForKey:kVisualStarsAmount];
      if (val > 0) bits |= (1ULL << 13);
    }
    if ([d boolForKey:kLeadDiagnostics])            bits |= (1ULL << 14);
    if ([d boolForKey:kProfileChangesLog])          bits |= (1ULL << 15);
    atomic_store_explicit(&sHotFlagsBits, bits, memory_order_release);
  }
  uint64_t res = atomic_load_explicit(&sHotFlagsBits, memory_order_relaxed);
  os_unfair_lock_unlock(&sHotFlagsLock);
  return res;
}

static os_log_t leadDiagOSLog(void) {
  static os_log_t logObj;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    logObj = os_log_create("com.lead.tweak", "diag");
  });
  return logObj;
}

static dispatch_queue_t perfFileQueue(void) {
  static dispatch_queue_t queue;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    queue = dispatch_queue_create("com.lead.perf.file", DISPATCH_QUEUE_SERIAL);
  });
  return queue;
}

static NSString *leadPerfDirectory(void) {
  NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
  return [caches ?: NSTemporaryDirectory() stringByAppendingPathComponent:@"Lead"];
}

NSString *LeadPerfLogPath(void) {
  return [leadPerfDirectory() stringByAppendingPathComponent:@"lead_perf.log"];
}

NSInteger LeadPerfLogSize(void) {
  NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:LeadPerfLogPath() error:nil];
  return (NSInteger)[attrs fileSize];
}

void LeadPerfLogClear(void) {
  dispatch_async(perfFileQueue(), ^{
    [[NSFileManager defaultManager] removeItemAtPath:LeadPerfLogPath() error:nil];
  });
}

void LeadDiagRingRecord(NSString *line) {
  if (!line.length) return;
  double ts = [NSDate date].timeIntervalSince1970;
  NSDictionary *entry = @{ @"t" : @(ts), @"text" : [line copy] };
  os_unfair_lock_lock(&sRingLock);
  if (!sLaunchLines) sLaunchLines = [NSMutableArray arrayWithCapacity:kLaunchCap];
  if (!sRecentLines) sRecentLines = [NSMutableArray arrayWithCapacity:256];
  if (sLaunchLines.count < kLaunchCap) {
    [sLaunchLines addObject:entry];
  }
  if (sRecentLines.count >= kRecentCap) {
    [sRecentLines removeObjectAtIndex:0];
  }
  [sRecentLines addObject:entry];
  os_unfair_lock_unlock(&sRingLock);
}

NSArray<NSDictionary *> *LeadDiagLaunchLines(void) {
  os_unfair_lock_lock(&sRingLock);
  NSArray<NSDictionary *> *copy = sLaunchLines ? [sLaunchLines copy] : @[];
  os_unfair_lock_unlock(&sRingLock);
  return copy;
}

NSArray<NSDictionary *> *LeadDiagRecentLines(void) {
  os_unfair_lock_lock(&sRingLock);
  NSArray<NSDictionary *> *copy = sRecentLines ? [sRecentLines copy] : @[];
  os_unfair_lock_unlock(&sRingLock);
  return copy;
}

static void appendToPerfFile(NSString *fullLine) {
  NSDate *now = [NSDate date];
  dispatch_async(perfFileQueue(), ^{
    static NSDateFormatter *fmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      fmt = [NSDateFormatter new];
      fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
      fmt.dateFormat = @"HH:mm:ss.SSS";
    });
    NSString *dir = leadPerfDirectory();
    NSString *path = LeadPerfLogPath();
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    unsigned long long size = [[fm attributesOfItemAtPath:path error:nil] fileSize];
    if (size > kPerfLogLimit) {
      NSData *existing = [NSData dataWithContentsOfFile:path];
      if (existing.length > kPerfLogLimit / 2) {
        NSData *tail = [existing subdataWithRange:NSMakeRange(existing.length - (NSUInteger)(kPerfLogLimit / 2), (NSUInteger)(kPerfLogLimit / 2))];
        [tail writeToFile:path atomically:YES];
      }
    }
    if (![fm fileExistsAtPath:path]) {
      [fm createFileAtPath:path contents:nil attributes:nil];
    }
    NSString *row = [NSString stringWithFormat:@"%@ %@\n", [fmt stringFromDate:now], fullLine];
    NSData *data = [row dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) return;
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (fh) {
      [fh seekToEndOfFile];
      [fh writeData:data];
      [fh closeFile];
    }
  });
}

static void emitDiagLine(NSString *tag, NSString *line) {
  if (!line.length) return;
  NSString *full = [NSString stringWithFormat:@"[Lead] [LeadDiag:%@] %@", tag, line];
  os_log_with_type(leadDiagOSLog(), OS_LOG_TYPE_DEFAULT, "%{public}@", full);
  LeadDiagRingRecord(full);
  appendToPerfFile(full);
}

void LeadPerfLog(NSString *line) {
  emitDiagLine(@"perf", line);
}

void LeadMarkLog(NSString *line) {
  emitDiagLine(@"mark", line);
}

void LeadPerfSetMainPhase(const char *phase) {
  atomic_store_explicit(&sMainPhase, phase ? phase : "none", memory_order_relaxed);
}

void LeadPerfNetEnter(void) {
  atomic_fetch_add_explicit(&sNetActive, 1, memory_order_relaxed);
}

void LeadPerfNetLeave(void) {
  atomic_fetch_sub_explicit(&sNetActive, 1, memory_order_relaxed);
}

// Main-thread only: aggregates layout hook duration over 1-second windows.
void LeadPerfRecordLayoutMs(double ms) {
  static CFTimeInterval sWindowStart = 0;
  static double sSumMs = 0;
  static double sMaxMs = 0;
  static int sCount = 0;

  CFTimeInterval now = CACurrentMediaTime();
  if (sWindowStart == 0) {
    sWindowStart = now;
  }
  sCount++;
  sSumMs += ms;
  if (ms > sMaxMs) sMaxMs = ms;

  if (now - sWindowStart >= 1.0) {
    if (sSumMs >= 16.0) {
      LeadPerfLog([NSString stringWithFormat:@"layout n=%d sum=%.1f max=%.1f", sCount, sSumMs, sMaxMs]);
    }
    sWindowStart = now;
    sSumMs = 0;
    sMaxMs = 0;
    sCount = 0;
  }
}

static const char *thermalName(NSProcessInfoThermalState state) {
  switch (state) {
    case NSProcessInfoThermalStateNominal: return "nominal";
    case NSProcessInfoThermalStateFair: return "fair";
    case NSProcessInfoThermalStateSerious: return "serious";
    case NSProcessInfoThermalStateCritical: return "critical";
    default: return "unknown";
  }
}

static unsigned long long residentFootprintMB(void) {
  task_vm_info_data_t info;
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
    return (unsigned long long)(info.phys_footprint / (1024ULL * 1024ULL));
  }
  return 0;
}

static long long freeDiskSpaceMB(void) {
  NSURL *home = [NSURL fileURLWithPath:NSHomeDirectory()];
  NSNumber *bytes = nil;
  if ([home getResourceValue:&bytes forKey:NSURLVolumeAvailableCapacityForImportantUsageKey error:nil] && bytes) {
    return bytes.longLongValue / (1024LL * 1024LL);
  }
  NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfFileSystemForPath:NSHomeDirectory() error:nil];
  NSNumber *fallback = attrs[NSFileSystemFreeSize];
  return fallback ? (fallback.longLongValue / (1024LL * 1024LL)) : -1;
}

static void logSystemStateIfNeeded(BOOL force) {
  static NSInteger sLastThermal = -1;
  static int sLastLowPower = -1;
  static CFTimeInterval sLastLogged = 0;

  NSProcessInfo *pi = [NSProcessInfo processInfo];
  NSProcessInfoThermalState thermal = pi.thermalState;
  BOOL lowPower = pi.isLowPowerModeEnabled;
  unsigned long long availMB = (unsigned long long)(os_proc_available_memory() / (1024ULL * 1024ULL));
  unsigned long long rssMB = residentFootprintMB();
  long long freeMB = freeDiskSpaceMB();

  CFTimeInterval now = CACurrentMediaTime();
  BOOL changed = (sLastThermal != (NSInteger)thermal) || (sLastLowPower != (lowPower ? 1 : 0));
  BOOL elevated = (thermal != NSProcessInfoThermalStateNominal) || lowPower || (availMB > 0 && availMB < 150) || (freeMB >= 0 && freeMB < 1024);
  BOOL heartbeat = (sLastLogged == 0) || (now - sLastLogged >= 60.0);

  if (force || changed || elevated || heartbeat) {
    sLastThermal = (NSInteger)thermal;
    sLastLowPower = lowPower ? 1 : 0;
    sLastLogged = now;
    LeadPerfLog([NSString stringWithFormat:@"sys thermal=%s lowPower=%d freeMB=%lld availMB=%llu rssMB=%llu",
                                           thermalName(thermal), lowPower ? 1 : 0, freeMB, availMB, rssMB]);
  }
}

static void logStartupSnapshot(void) {
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *bundleId = [NSBundle mainBundle].bundleIdentifier ?: @"";
    NSString *prefsPath = [[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences"]
        stringByAppendingPathComponent:[bundleId stringByAppendingString:@".plist"]];
    NSString *recentPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/lead_recent_messages.plist"];
    NSString *snapPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/lead_text_snapshots.plist"];
    NSString *histPath = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/lead_edit_history.plist"];
    unsigned long long prefsKB = [[fm attributesOfItemAtPath:prefsPath error:nil] fileSize] / 1024ULL;
    unsigned long long recentKB = [[fm attributesOfItemAtPath:recentPath error:nil] fileSize] / 1024ULL;
    unsigned long long snapKB = [[fm attributesOfItemAtPath:snapPath error:nil] fileSize] / 1024ULL;
    unsigned long long histKB = [[fm attributesOfItemAtPath:histPath error:nil] fileSize] / 1024ULL;
    NSString *counts = [TLParser perfCountersSummary] ?: @"";
    LeadPerfLog([NSString stringWithFormat:@"start prefsKB=%llu recentKB=%llu snapKB=%llu histKB=%llu %@", prefsKB, recentKB, snapKB, histKB, counts]);
    logSystemStateIfNeeded(YES);
  });
}

void LeadPerfStartMonitors(void) {
  if ([[NSBundle mainBundle].bundlePath hasSuffix:@".appex"]) return;

  static dispatch_once_t once;
  dispatch_once(&once, ^{
    dispatch_async(dispatch_get_main_queue(), ^{
      UIApplication *app = [UIApplication sharedApplication];
      if (app && app.applicationState == UIApplicationStateBackground) {
        atomic_store(&sForeground, false);
      }
    });
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
      atomic_store(&sForeground, false);
    }];
    [nc addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
      atomic_store(&sForeground, true);
    }];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(__unused NSNotification *note) {
      atomic_store(&sForeground, true);
    }];

    static dispatch_queue_t sWatchdogQueue;
    static dispatch_queue_t sBgProbeQueue;
    static dispatch_source_t sTimer;

    dispatch_queue_attr_t wdAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    sWatchdogQueue = dispatch_queue_create("com.lead.perf.watchdog", wdAttr);
    dispatch_queue_attr_t bgAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    sBgProbeQueue = dispatch_queue_create("com.lead.perf.bgprobe", bgAttr);

    static atomic_uint_fast64_t sMainAckGen = 0;
    static atomic_uint_fast64_t sMainAckUs = 0;
    static atomic_uint_fast64_t sBgAckGen = 0;
    static atomic_uint_fast64_t sBgAckUs = 0;

    __block uint64_t mainGen = 0;
    __block BOOL mainPending = NO;
    __block CFTimeInterval mainSentAt = 0;
    __block CFTimeInterval mainLastOngoing = 0;

    __block uint64_t bgGen = 0;
    __block BOOL bgPending = NO;
    __block CFTimeInterval bgSentAt = 0;
    __block CFTimeInterval bgLastOngoing = 0;

    __block uint32_t ticks = 0;

    sTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sWatchdogQueue);
    dispatch_source_set_timer(sTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                              (uint64_t)(200 * NSEC_PER_MSEC),
                              (uint64_t)(20 * NSEC_PER_MSEC));
    dispatch_source_set_event_handler(sTimer, ^{
      if (!atomic_load(&sForeground)) {
        mainPending = NO;
        bgPending = NO;
        return;
      }

      CFTimeInterval now = CACurrentMediaTime();

      // 1. Main queue watchdog
      if (!mainPending) {
        mainGen++;
        uint64_t expected = mainGen;
        mainSentAt = now;
        mainLastOngoing = 0;
        mainPending = YES;
        dispatch_async(dispatch_get_main_queue(), ^{
          atomic_store_explicit(&sMainAckUs, (uint64_t)(CACurrentMediaTime() * 1000000.0), memory_order_relaxed);
          atomic_store_explicit(&sMainAckGen, expected, memory_order_release);
        });
      } else if (atomic_load_explicit(&sMainAckGen, memory_order_acquire) == mainGen) {
        double ackAt = (double)atomic_load_explicit(&sMainAckUs, memory_order_relaxed) / 1000000.0;
        double elapsedMs = (ackAt - mainSentAt) * 1000.0;
        if (elapsedMs >= 300.0) {
          const char *phase = atomic_load_explicit(&sMainPhase, memory_order_relaxed);
          int net = atomic_load_explicit(&sNetActive, memory_order_relaxed);
          LeadPerfLog([NSString stringWithFormat:@"main-stall ms=%.0f phase=%s net=%d", elapsedMs, phase, net]);
        }
        mainPending = NO;
      } else {
        double elapsedMs = (now - mainSentAt) * 1000.0;
        if (elapsedMs >= 2000.0 && (mainLastOngoing == 0 || now - mainLastOngoing >= 5.0)) {
          mainLastOngoing = now;
          const char *phase = atomic_load_explicit(&sMainPhase, memory_order_relaxed);
          int net = atomic_load_explicit(&sNetActive, memory_order_relaxed);
          LeadPerfLog([NSString stringWithFormat:@"main-stall ongoing ms=%.0f phase=%s net=%d", elapsedMs, phase, net]);
        }
      }

      // 2. Background utility queue watchdog
      if (!bgPending) {
        bgGen++;
        uint64_t expected = bgGen;
        bgSentAt = now;
        bgLastOngoing = 0;
        bgPending = YES;
        dispatch_async(sBgProbeQueue, ^{
          atomic_store_explicit(&sBgAckUs, (uint64_t)(CACurrentMediaTime() * 1000000.0), memory_order_relaxed);
          atomic_store_explicit(&sBgAckGen, expected, memory_order_release);
        });
      } else if (atomic_load_explicit(&sBgAckGen, memory_order_acquire) == bgGen) {
        double ackAt = (double)atomic_load_explicit(&sBgAckUs, memory_order_relaxed) / 1000000.0;
        double elapsedMs = (ackAt - bgSentAt) * 1000.0;
        if (elapsedMs >= 500.0) {
          int net = atomic_load_explicit(&sNetActive, memory_order_relaxed);
          LeadPerfLog([NSString stringWithFormat:@"bg-stall ms=%.0f leadActive=%d", elapsedMs, net > 0 ? 1 : 0]);
        }
        bgPending = NO;
      } else {
        double elapsedMs = (now - bgSentAt) * 1000.0;
        if (elapsedMs >= 2000.0 && (bgLastOngoing == 0 || now - bgLastOngoing >= 5.0)) {
          bgLastOngoing = now;
          int net = atomic_load_explicit(&sNetActive, memory_order_relaxed);
          LeadPerfLog([NSString stringWithFormat:@"bg-stall ongoing ms=%.0f leadActive=%d", elapsedMs, net > 0 ? 1 : 0]);
        }
      }

      // 3. System state every ~10 seconds (50 * 200ms)
      ticks++;
      if (ticks % 50 == 0) {
        logSystemStateIfNeeded(NO);
      }
    });
    dispatch_resume(sTimer);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      logStartupSnapshot();
    });
  });
}
