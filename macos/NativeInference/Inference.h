#import <WebKit/WebKit.h>

// One handler owns one job. No session is shared with a later recording.
#ifdef __cplusplus
extern "C" {
#endif
// Only the separately assembled test bundle has the shared model graph.
bool Audio2TXTUsesSharedEncoder(void);
void Audio2TXTInstallInference(WKUserContentController * _Nonnull controller,
                              NSURL * _Nonnull models, NSURL * _Nonnull page, NSString * _Nonnull hotwords,
                              dispatch_group_t _Nonnull inFlight);
#ifdef __cplusplus
}
#endif
