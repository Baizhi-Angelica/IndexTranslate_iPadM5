//
//  ITXLlama.h
//  Minimal C bridge over llama.cpp for the iPad translator & LAN server.
//
//  设计原则：Swift 只看到"加载模型 / 给一段完整 prompt / 拿回文本或流式 token"，
//  tokenize / decode / sampler / KV 清理 / low-think 预算全部留在 C 里，减少 Swift 侧 FFI 出错面。
//

#ifndef ITX_LLAMA_H
#define ITX_LLAMA_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct itx_context itx_context;

typedef struct itx_kv_layout {
    uint32_t trained_context;
    uint64_t f16_bytes_per_token;
    uint64_t q8_bytes_per_token;
} itx_kv_layout;

/// 未知架构或缺失维度时每 token 字节数为 0。
itx_kv_layout itx_read_kv_layout(const char *path);

typedef struct itx_stats {
    int32_t prompt_tokens;
    int32_t gen_tokens;
    int32_t prompt_ms;
    int32_t gen_ms;
    int32_t aborted;
    int32_t length_limited;
    int32_t think_budget_triggered;
} itx_stats;

typedef struct itx_gen_params {
    int32_t  max_tokens;
    float    temperature;          // <= 0 表示 greedy
    float    top_p;                // <= 0 或 >= 1 表示不启用
    int32_t  top_k;                // <= 0 表示不启用
    uint32_t seed;                 // 0 表示使用时间戳随机种子
    int32_t  think_budget_tokens;  // <= 0 表示不限制思考长度；> 0 表示处于 <think> 内超过该 token 数时强制闭合 </think>
    int32_t  initially_thinking;   // 1 表示 prompt 末尾已打开 <think>，0 表示未打开
} itx_gen_params;

/// 流式 token 回调。空串用于每批解码前检查取消。返回 0 继续生成，返回非 0 立刻中止生成。
typedef int32_t (*itx_token_callback)(const char *piece, int32_t piece_len, void *user_data);

/// 加载 GGUF 并建好 context。失败返回 NULL。
/// n_gpu_layers: 设备上用 999（全部 offload 到 Metal），模拟器用 0。
itx_context *itx_load(const char *model_path,
                      int32_t n_threads,
                      int32_t n_ctx,
                      int32_t n_gpu_layers,
                      int32_t q8_kv);

void itx_free(itx_context *ctx);

/// 把模型描述写进 buf，返回写入长度。
int32_t itx_model_desc(itx_context *ctx, char *buf, int32_t buf_len);

/// 模型权重总字节数（失败返回 0）。
uint64_t itx_model_size_bytes(itx_context *ctx);

/// 当前进程剩余可用 Jetsam 内存字节数（iOS/iPadOS 通过 os_proc_available_memory 查询，其他平台返回 0）。
uint64_t itx_available_memory_bytes(void);

/// 使用模型 GGUF 内置聊天模板格式化消息。
/// 返回写入字节数（不含 \0）；若模型无模板或不支持，返回负值。
int32_t itx_format_chat(itx_context *ctx,
                        const char * const *roles,
                        const char * const *contents,
                        int32_t n_msg,
                        int32_t add_assistant,
                        char *out,
                        int32_t out_cap);

void itx_pause_translation(int32_t paused);

/// 一次性生成（翻译主路径使用，保持向后兼容）。
/// out 会写入以 \0 结尾的 UTF-8 文本，返回写入字节数（不含 \0），负数表示失败：
///   -1 参数错 / -2 tokenize 失败 / -3 prompt 超出 context / -4 decode 失败 / -6 切后台暂停
int32_t itx_generate(itx_context *ctx,
                     const char *prompt,
                     int32_t max_tokens,
                     char *out,
                     int32_t out_cap,
                     itx_stats *stats);

/// 流式生成（局域网 server / 多模型 / low think 使用）。
/// 返回 0 表示正常结束（或被 callback 中止），负数表示错误：
///   -1 参数错 / -2 tokenize 失败 / -3 prompt 超出 context / -4 decode 失败 / -5 sampler 创建失败
int32_t itx_generate_stream(itx_context *ctx,
                            const char *prompt,
                            const itx_gen_params *params,
                            itx_token_callback callback,
                            void *user_data,
                            itx_stats *stats);

const char *itx_system_info(void);

/// 最近一次 llama.cpp 的日志（截断到 8 KB，线程安全）。
const char *itx_last_log(void);
void itx_clear_log(void);

/// 把后续日志追加写进文件（App 的 Documents 目录，可在「文件」App 里取走）。
/// 传 NULL 关闭。返回 0 成功。
int32_t itx_set_log_path(const char *path);

#ifdef __cplusplus
}
#endif

#endif /* ITX_LLAMA_H */
