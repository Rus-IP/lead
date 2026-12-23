#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

NSData *decompressGzip(const void *input, size_t inputLen);
void LeadPerfLog(NSString *line);
void LeadDiagRingRecord(NSString *line);
uint64_t LeadHotFlags(void);
void LeadHotFlagsInvalidate(void);

static const uint64_t LeadFlagAntiRevoke         = 1ULL << 0;
static const uint64_t LeadFlagAntiSelfDestruct   = 1ULL << 1;
static const uint64_t LeadFlagAntiAutoDelete     = 1ULL << 2;
static const uint64_t LeadFlagAntiEdit           = 1ULL << 3;
static const uint64_t LeadFlagShowIosRestricted  = 1ULL << 4;
static const uint64_t LeadFlagDisableForward     = 1ULL << 5;
static const uint64_t LeadFlagHideProxyPromo     = 1ULL << 6;
static const uint64_t LeadFlagDisableAllAds      = 1ULL << 7;
static const uint64_t LeadFlagGhostMode          = 1ULL << 8;
static const uint64_t LeadFlagGhostKeepVoice     = 1ULL << 9;
static const uint64_t LeadFlagDownloadStories    = 1ULL << 10;
static const uint64_t LeadFlagHideStories        = 1ULL << 11;
static const uint64_t LeadFlagSaveDeletedStories = 1ULL << 12;
static const uint64_t LeadFlagVisualStars        = 1ULL << 13;
static const uint64_t LeadFlagDiagnostics        = 1ULL << 14;
static const uint64_t LeadFlagProfileChangesLog  = 1ULL << 15;

#ifdef __cplusplus
}
#endif
