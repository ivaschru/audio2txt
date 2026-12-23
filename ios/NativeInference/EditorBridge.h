#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif
// Вызываются с последовательной очереди оформления. При ошибке сохраняем
// исходный текст, а при уходе в фон выгружаем тяжёлую сессию ONNX Runtime.
NSString * _Nullable FormatVoice(NSString * _Nonnull raw);
void ReleaseFormatter(void);
#ifdef __cplusplus
}
#endif
