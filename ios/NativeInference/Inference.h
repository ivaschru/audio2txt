#import <WebKit/WebKit.h>

// One handler owns one job. No session is shared with a later recording.
#ifdef __cplusplus
extern "C" {
#endif
// Старые прототипы выбирают граф по фактически собранной библиотеке.
bool Audio2TXTUsesSharedEncoder(void);
void Audio2TXTInstallInference(WKUserContentController * _Nonnull controller,
                              NSURL * _Nonnull models, NSURL * _Nonnull page);
// Диктовку выбирает приложение при создании задания. Отключение разметки
// говорящих в обычной записи само по себе не включает фильтрацию Silero.
void Audio2TXTInstallInferenceForJob(WKUserContentController * _Nonnull controller,
                                    NSURL * _Nonnull models, NSURL * _Nonnull page, bool dictation,
                                    NSString * _Nonnull hotwords, dispatch_group_t _Nonnull inFlight);
#ifdef __cplusplus
}
#endif

// Feed mono Float32 at 16 kHz on one serial executor per session.
@interface A2PhraseRecognizer : NSObject
// В экспериментальной сборке для коротких фраз можно заменить только
// энкодер. Остальные этапы диктовки общие с обычным распознавателем.
- (instancetype _Nonnull)initWithEncoderStages:(NSArray * _Nonnull)stages;
- (NSString * _Nullable)recognize:(NSData * _Nonnull)pcm models:(NSURL * _Nonnull)models
                             hints:(NSString * _Nonnull)hints caseHints:(NSString * _Nonnull)caseHints
                             error:(NSError * _Nullable * _Nullable)error;
@end
