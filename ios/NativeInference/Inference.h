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
                                    NSString * _Nonnull hotwords);
#ifdef __cplusplus
}
#endif
