#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

NSData *decompressGzip(const void *input, size_t inputLen);
void LeadPerfLog(NSString *line);
void LeadDiagRingRecord(NSString *line);

#ifdef __cplusplus
}
#endif
