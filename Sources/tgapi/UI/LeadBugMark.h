#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

// Shows or hides the floating Bug Mark flag button immediately. Main thread only.
void LeadBugMarkApply(BOOL on);

// Number of kept marks on disk (fast cached check).
NSUInteger LeadBugMarkCountOnDisk(void);

// Zips all kept marks (+ lead_perf.log if present) into a temporary archive.
// `done` is called on the main thread with the zip URL (or nil) and mark count.
void LeadBugMarkZip(void (^done)(NSURL *zipURL, NSUInteger markCount));

// Deletes all kept mark files, temporary archives, and Lead diagnostic/perf logs.
// Mark numbering continues across resets (per softdev rules).
void LeadBugMarkReset(void (^done)(NSUInteger deletedFiles));

// Presents the Bug Mark & Diagnostics settings sheet (used on long press of the flag).
void LeadBugMarkPresentSettings(void);

#ifdef __cplusplus
}
#endif
