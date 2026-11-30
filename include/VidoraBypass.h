// VidoraBypass 对外头文件
//
// 主工程（侧载包里的 App）在启动早期调一次 vb_install()，
// 之后 App Group 容器与 UserDefaults 家族键就都走补丁逻辑。
//
// 用法（ObjC 主工程）：
//     extern int vb_install(void);   // 或 #import "VidoraBypass.h"
//     ...
//     - (BOOL)application:didFinishLaunchingWithOptions: {
//         vb_install();
//         ...
//     }
//
// 用法（已有的 dylib / tweak 里）：
//     #include "VidoraBypass.h"
//     static void __attribute__((constructor)) vb_boot(void) { vb_install(); }

#ifndef VIDORA_BYPASS_H
#define VIDORA_BYPASS_H

#ifdef __cplusplus
extern "C" {
#endif

/// 安装所有 hook，返回成功安装的 hook 数（>=1 表示 App Group 那条已生效）。
/// 幂等：重复调用不会重复包装。
int vb_install(void);

/// 版本号，形如 0x010007（1.0.7）。日志里打一下便于核对。
int vb_version(void);

#ifdef __cplusplus
}
#endif

#endif /* VIDORA_BYPASS_H */
