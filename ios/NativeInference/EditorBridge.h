#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif
// Вызываются с последовательной очереди оформления. При ошибке сохраняем
// исходный текст, после каждой фразы выгружаем тяжёлую сессию ONNX Runtime.
NSString * _Nullable FormatVoice(NSString * _Nonnull raw, NSString * _Nonnull file);
void ReleaseFormatter(void);
#ifdef __cplusplus
}
#endif
