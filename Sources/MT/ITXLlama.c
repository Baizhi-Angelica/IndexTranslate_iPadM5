//
//  ITXLlama.c
//  llama.cpp C 桥。API 对齐 b12397（xcframework 里的 llama.h）。
//

#include "ITXLlama.h"
#include "llama.h"

#include <pthread.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef __APPLE__
#include <os/proc.h>
#endif

struct itx_context {
    struct llama_model       *model;
    struct llama_context     *ctx;
    const struct llama_vocab *vocab;
    struct llama_sampler     *sampler;
    llama_token              *tokens;
    int32_t                   tokens_cap;
};

static pthread_once_t g_backend_once = PTHREAD_ONCE_INIT;

// 设备上没有 Xcode 控制台：把 llama.cpp 的日志存一份，给 App 的「信息」面板显示。
// 审计修复：加 pthread_mutex_t 保护 g_log_buf / g_log_file，避免多线程同时读写导致崩溃。
#define ITX_LOG_CAP 8192
static pthread_mutex_t g_log_mutex = PTHREAD_MUTEX_INITIALIZER;
static char g_log_buf[ITX_LOG_CAP] = {0};
static size_t g_log_len = 0;
static FILE *g_log_file = NULL;

static void itx_log_callback(enum ggml_log_level level, const char *text, void *user_data) {
    (void)level;
    (void)user_data;
    if (text == NULL) {
        return;
    }
    fputs(text, stderr);

    pthread_mutex_lock(&g_log_mutex);
    if (g_log_file != NULL) {
        fputs(text, g_log_file);
        fflush(g_log_file);
    }
    size_t add = strlen(text);
    if (g_log_len + add >= (size_t)ITX_LOG_CAP) {
        // 满了就丢掉前半段，保留最近的日志
        size_t keep = ITX_LOG_CAP / 2;
        if (g_log_len > keep) {
            memmove(g_log_buf, g_log_buf + (g_log_len - keep), keep);
            g_log_len = keep;
            g_log_buf[g_log_len] = '\0';
        }
    }
    size_t room = (size_t)ITX_LOG_CAP - g_log_len - 1;
    if (add > room) {
        add = room;
    }
    if (add > 0) {
        memcpy(g_log_buf + g_log_len, text, add);
        g_log_len += add;
        g_log_buf[g_log_len] = '\0';
    }
    pthread_mutex_unlock(&g_log_mutex);
}

int32_t itx_set_log_path(const char *path) {
    pthread_mutex_lock(&g_log_mutex);
    if (g_log_file != NULL) {
        fclose(g_log_file);
        g_log_file = NULL;
    }
    if (path == NULL) {
        pthread_mutex_unlock(&g_log_mutex);
        return 0;
    }
    g_log_file = fopen(path, "a");
    int32_t result = (g_log_file == NULL) ? -1 : 0;
    pthread_mutex_unlock(&g_log_mutex);
    return result;
}

const char *itx_last_log(void) {
    static _Thread_local char snapshot[ITX_LOG_CAP];
    pthread_mutex_lock(&g_log_mutex);
    memcpy(snapshot, g_log_buf, g_log_len + 1);
    pthread_mutex_unlock(&g_log_mutex);
    return snapshot;
}

void itx_clear_log(void) {
    pthread_mutex_lock(&g_log_mutex);
    g_log_buf[0] = '\0';
    g_log_len = 0;
    pthread_mutex_unlock(&g_log_mutex);
}

static void itx_backend_init_impl(void) {
    llama_log_set(itx_log_callback, NULL);
    llama_backend_init();
}

static void itx_backend_init_once(void) {
    pthread_once(&g_backend_once, itx_backend_init_impl);
}

itx_context *itx_load(const char *model_path,
                      int32_t n_threads,
                      int32_t n_ctx,
                      int32_t n_gpu_layers,
                      int32_t q8_kv) {
    if (model_path == NULL) {
        return NULL;
    }
    itx_backend_init_once();

    struct llama_model_params mparams = llama_model_default_params();
    mparams.n_gpu_layers = n_gpu_layers;

    struct llama_model *model = llama_model_load_from_file(model_path, mparams);
    if (model == NULL) {
        return NULL;
    }

    struct llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx           = (uint32_t)(n_ctx > 0 ? n_ctx : 2048);
    cparams.n_batch         = 1024;
    cparams.n_threads       = n_threads;
    cparams.n_threads_batch = n_threads;
    cparams.no_perf         = true;
    // 仅局域网服务可显式开启。主翻译器沿用 llama.cpp 的默认参数。
    if (q8_kv) {
        cparams.type_k = GGML_TYPE_Q8_0;
        cparams.type_v = GGML_TYPE_Q8_0;
        cparams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED;
    }

    struct llama_context *ctx = llama_init_from_model(model, cparams);
    if (ctx == NULL) {
        llama_model_free(model);
        return NULL;
    }

    struct llama_sampler *sampler = llama_sampler_init_greedy();
    if (sampler == NULL) {
        llama_free(ctx);
        llama_model_free(model);
        return NULL;
    }

    itx_context *handle = (itx_context *)calloc(1, sizeof(itx_context));
    if (handle == NULL) {
        llama_sampler_free(sampler);
        llama_free(ctx);
        llama_model_free(model);
        return NULL;
    }

    handle->model      = model;
    handle->ctx        = ctx;
    handle->vocab      = llama_model_get_vocab(model);
    handle->sampler    = sampler;
    handle->tokens     = NULL;
    handle->tokens_cap = 0;
    return handle;
}

void itx_free(itx_context *handle) {
    if (handle == NULL) {
        return;
    }
    if (handle->sampler) {
        llama_sampler_free(handle->sampler);
    }
    if (handle->tokens) {
        free(handle->tokens);
    }
    if (handle->ctx) {
        llama_free(handle->ctx);
    }
    if (handle->model) {
        llama_model_free(handle->model);
    }
    free(handle);
}

int32_t itx_model_desc(itx_context *handle, char *buf, int32_t buf_len) {
    if (handle == NULL || buf == NULL || buf_len <= 1) {
        return -1;
    }
    return llama_model_desc(handle->model, buf, (size_t)buf_len);
}

uint64_t itx_model_size_bytes(itx_context *handle) {
    if (handle == NULL || handle->model == NULL) {
        return 0;
    }
    return llama_model_size(handle->model);
}

uint64_t itx_available_memory_bytes(void) {
#ifdef __APPLE__
    return (uint64_t)os_proc_available_memory();
#else
    return 0;
#endif
}

const char *itx_system_info(void) {
    return llama_print_system_info();
}

int32_t itx_format_chat(itx_context *handle,
                        const char * const *roles,
                        const char * const *contents,
                        int32_t n_msg,
                        int32_t add_assistant,
                        char *out,
                        int32_t out_cap) {
    if (handle == NULL || handle->model == NULL || roles == NULL || contents == NULL ||
        n_msg <= 0 || out == NULL || out_cap <= 1) {
        return -1;
    }

    const char *tmpl = llama_model_chat_template(handle->model, NULL);
    if (tmpl == NULL || tmpl[0] == '\0') {
        return -2;
    }

    struct llama_chat_message *msgs = (struct llama_chat_message *)calloc((size_t)n_msg, sizeof(struct llama_chat_message));
    if (msgs == NULL) {
        return -3;
    }
    for (int32_t i = 0; i < n_msg; i++) {
        msgs[i].role    = roles[i] ? roles[i] : "user";
        msgs[i].content = contents[i] ? contents[i] : "";
    }

    int32_t needed = llama_chat_apply_template(tmpl, msgs, (size_t)n_msg, add_assistant != 0, out, out_cap - 1);
    free(msgs);
    if (needed < 0) {
        return -4;
    }
    if (needed >= out_cap) {
        out[0] = '\0';
        return -5;
    }
    out[needed] = '\0';
    return needed;
}

static int32_t itx_ensure_tokens(itx_context *handle, int32_t need) {
    if (need <= handle->tokens_cap) {
        return 0;
    }
    int32_t cap = handle->tokens_cap > 0 ? handle->tokens_cap : 256;
    while (cap < need) {
        cap *= 2;
    }
    llama_token *next = (llama_token *)realloc(handle->tokens, sizeof(llama_token) * (size_t)cap);
    if (next == NULL) {
        return -1;
    }
    handle->tokens     = next;
    handle->tokens_cap = cap;
    return 0;
}

// 已提交的批次结束后，不再提交下一批 Metal 工作。
static atomic_bool translation_paused = false;

void itx_pause_translation(int32_t paused) {
    atomic_store(&translation_paused, paused != 0);
}

int32_t itx_generate(itx_context *handle,
                     const char *prompt,
                     int32_t max_tokens,
                     char *out,
                     int32_t out_cap,
                     itx_stats *stats) {
    if (handle == NULL || prompt == NULL || out == NULL || out_cap <= 1) {
        return -1;
    }
    out[0] = '\0';
    if (stats != NULL) {
        memset(stats, 0, sizeof(itx_stats));
    }

    const int32_t prompt_len = (int32_t)strlen(prompt);

    int32_t need = llama_tokenize(handle->vocab, prompt, prompt_len, NULL, 0, false, true);
    if (need < 0) {
        need = -need;
    }
    if (need <= 0) {
        return -2;
    }
    if (itx_ensure_tokens(handle, need) != 0) {
        return -2;
    }

    int32_t n_prompt = llama_tokenize(handle->vocab, prompt, prompt_len,
                                      handle->tokens, handle->tokens_cap,
                                      false, true);
    if (n_prompt < 0) {
        return -2;
    }

    const uint32_t n_ctx = llama_n_ctx(handle->ctx);
    if ((uint32_t)n_prompt + 16u >= n_ctx) {
        return -3;
    }
    if ((uint32_t)(n_prompt + max_tokens) >= n_ctx) {
        max_tokens = (int32_t)n_ctx - n_prompt - 16;
        if (max_tokens < 8) {
            return -3;
        }
    }

    if (atomic_load(&translation_paused)) return -6;
    // 每次翻译都是独立一句，清空 KV
    llama_memory_clear(llama_get_memory(handle->ctx), true);

    const int64_t t_prompt_start = llama_time_us();

    const int32_t chunk = 512;
    for (int32_t off = 0; off < n_prompt; off += chunk) {
        int32_t len = n_prompt - off;
        if (len > chunk) {
            len = chunk;
        }
        struct llama_batch batch = llama_batch_get_one(handle->tokens + off, len);
        if (atomic_load(&translation_paused)) return -6;
        if (llama_decode(handle->ctx, batch) != 0) {
            return -4;
        }
    }

    const int64_t t_gen_start = llama_time_us();

    int32_t written = 0;
    int32_t n_gen   = 0;
    for (int32_t i = 0; i < max_tokens; i++) {
        llama_token token = llama_sampler_sample(handle->sampler, handle->ctx, -1);
        if (llama_vocab_is_eog(handle->vocab, token)) {
            break;
        }

        char piece[256];
        int32_t n_piece = llama_token_to_piece(handle->vocab, token, piece,
                                               (int32_t)sizeof(piece), 0, false);
        if (n_piece > 0) {
            int32_t room = out_cap - 1 - written;
            // 审计修复：不在多字节 UTF-8 token 中间硬截断，空间不够直接干净结束
            if (n_piece > room) {
                break;
            }
            memcpy(out + written, piece, (size_t)n_piece);
            written += n_piece;
            if (written >= out_cap - 1) {
                n_gen++;
                break;
            }
        }

        n_gen++;
        struct llama_batch batch = llama_batch_get_one(&token, 1);
        if (atomic_load(&translation_paused)) return -6;
        if (llama_decode(handle->ctx, batch) != 0) {
            return -4;
        }
    }
    out[written] = '\0';

    if (stats != NULL) {
        const int64_t t_end  = llama_time_us();
        stats->prompt_tokens = n_prompt;
        stats->gen_tokens    = n_gen;
        stats->prompt_ms     = (int32_t)((t_gen_start - t_prompt_start) / 1000);
        stats->gen_ms        = (int32_t)((t_end - t_gen_start) / 1000);
    }
    return written;
}

static struct llama_sampler *itx_build_sampler(const itx_gen_params *params) {
    struct llama_sampler_chain_params sparams = llama_sampler_chain_default_params();
    sparams.no_perf = true;
    struct llama_sampler *chain = llama_sampler_chain_init(sparams);
    if (chain == NULL) {
        return NULL;
    }

    if (params->temperature <= 0.0001f) {
        llama_sampler_chain_add(chain, llama_sampler_init_greedy());
        return chain;
    }

    if (params->top_k > 0) {
        llama_sampler_chain_add(chain, llama_sampler_init_top_k(params->top_k));
    }
    if (params->top_p > 0.0f && params->top_p < 1.0f) {
        llama_sampler_chain_add(chain, llama_sampler_init_top_p(params->top_p, 1));
    }
    llama_sampler_chain_add(chain, llama_sampler_init_min_p(0.05f, 1));
    llama_sampler_chain_add(chain, llama_sampler_init_temp(params->temperature));
    uint32_t seed = params->seed != 0 ? params->seed : (uint32_t)(llama_time_us() & 0xFFFFFFFFu);
    llama_sampler_chain_add(chain, llama_sampler_init_dist(seed));
    return chain;
}

int32_t itx_generate_stream(itx_context *handle,
                            const char *prompt,
                            const itx_gen_params *params,
                            itx_token_callback callback,
                            void *user_data,
                            itx_stats *stats) {
    if (handle == NULL || prompt == NULL || params == NULL || callback == NULL) {
        return -1;
    }
    if (stats != NULL) {
        memset(stats, 0, sizeof(itx_stats));
    }

    int32_t max_tokens = params->max_tokens > 0 ? params->max_tokens : 512;
    const int32_t prompt_len = (int32_t)strlen(prompt);

    int32_t need = llama_tokenize(handle->vocab, prompt, prompt_len, NULL, 0, true, true);
    if (need < 0) {
        need = -need;
    }
    if (need <= 0) {
        return -2;
    }
    if (itx_ensure_tokens(handle, need) != 0) {
        return -2;
    }

    int32_t n_prompt = llama_tokenize(handle->vocab, prompt, prompt_len,
                                      handle->tokens, handle->tokens_cap,
                                      true, true);
    if (n_prompt < 0) {
        return -2;
    }

    const uint32_t n_ctx = llama_n_ctx(handle->ctx);
    if ((uint32_t)n_prompt + 16u >= n_ctx) {
        return -3;
    }
    if ((uint32_t)(n_prompt + max_tokens) >= n_ctx) {
        max_tokens = (int32_t)n_ctx - n_prompt - 16;
        if (max_tokens < 8) {
            return -3;
        }
    }

    struct llama_sampler *sampler = itx_build_sampler(params);
    if (sampler == NULL) {
        return -5;
    }

    if (callback("", 0, user_data)) {
        llama_sampler_free(sampler);
        if (stats) stats->aborted = 1;
        return 0;
    }
    llama_memory_clear(llama_get_memory(handle->ctx), true);

    const int64_t t_prompt_start = llama_time_us();

    const int32_t chunk = 512;
    for (int32_t off = 0; off < n_prompt; off += chunk) {
        if (callback("", 0, user_data)) {
            llama_sampler_free(sampler);
            if (stats) stats->aborted = 1;
            return 0;
        }
        int32_t len = n_prompt - off;
        if (len > chunk) {
            len = chunk;
        }
        struct llama_batch batch = llama_batch_get_one(handle->tokens + off, len);
        if (llama_decode(handle->ctx, batch) != 0) {
            llama_sampler_free(sampler);
            return -4;
        }
    }

    const int64_t t_gen_start = llama_time_us();

    bool in_think = (params->initially_thinking != 0);
    // 以扣除 prompt 后的真实可用输出为准。Low / Medium 最多消耗一半，给正文留空间。
    const int32_t requested_budget = params->think_budget_tokens;
    const int32_t half = max_tokens > 1 ? max_tokens / 2 : 1;
    const int32_t think_budget = requested_budget > half ? half : requested_budget;
    int32_t think_tokens = 0;
    bool budget_triggered = false;
    bool aborted = false;

    // 滚动尾窗用于检测模型自己输出了 </think> 或 <think>
    char tail_buf[64] = {0};
    size_t tail_len = 0;

    int32_t n_gen = 0;
    bool length_limited = false;
    while (n_gen < max_tokens) {
        if (callback("", 0, user_data)) {
            aborted = true;
            break;
        }
        // Low Think 预算控制：若模型仍在 <think> 内且已达预算，注入 "\n</think>\n\n" 迫使转入最终回答
        if (in_think && think_budget > 0 && think_tokens >= think_budget) {
            const char *close_str = "\n</think>\n\n";
            const int32_t close_len = (int32_t)strlen(close_str);
            llama_token close_tokens[16];
            int32_t n_close = llama_tokenize(handle->vocab, close_str, close_len,
                                             close_tokens, 16, false, true);
            if (n_close <= 0 || n_close > 16) {
                llama_sampler_free(sampler);
                return -2;
            }
            if (n_close > max_tokens - n_gen) {
                length_limited = true;
                break;
            }
            if (callback(close_str, close_len, user_data) != 0) {
                aborted = true;
                break;
            }
            struct llama_batch cbatch = llama_batch_get_one(close_tokens, n_close);
            if (callback("", 0, user_data)) {
                aborted = true;
                break;
            }
            if (llama_decode(handle->ctx, cbatch) != 0) {
                llama_sampler_free(sampler);
                return -4;
            }
            n_gen += n_close;
            in_think = false;
            budget_triggered = true;
            continue;
        }

        llama_token token = llama_sampler_sample(sampler, handle->ctx, -1);
        if (llama_vocab_is_eog(handle->vocab, token)) {
            break;
        }

        char piece[256];
        int32_t n_piece = llama_token_to_piece(handle->vocab, token, piece,
                                               (int32_t)sizeof(piece), 0, true);
        if (n_piece > 0) {
            if (callback(piece, n_piece, user_data) != 0) {
                aborted = true;
                break;
            }
            // 更新滚动尾窗并检查 <think> / </think>
            size_t copy_len = (size_t)n_piece;
            if (copy_len >= sizeof(tail_buf) - 1) {
                memcpy(tail_buf, piece + (copy_len - (sizeof(tail_buf) - 1)), sizeof(tail_buf) - 1);
                tail_len = sizeof(tail_buf) - 1;
            } else {
                if (tail_len + copy_len >= sizeof(tail_buf)) {
                    size_t drop = (tail_len + copy_len) - (sizeof(tail_buf) - 1);
                    memmove(tail_buf, tail_buf + drop, tail_len - drop);
                    tail_len -= drop;
                }
                memcpy(tail_buf + tail_len, piece, copy_len);
                tail_len += copy_len;
            }
            tail_buf[tail_len] = '\0';

            if (!in_think && strstr(tail_buf, "<think>") != NULL) {
                in_think = true;
                think_tokens = 0;
                tail_buf[0] = '\0';
                tail_len = 0;
            } else if (in_think && strstr(tail_buf, "</think>") != NULL) {
                in_think = false;
                tail_buf[0] = '\0';
                tail_len = 0;
            }
        }

        if (in_think) {
            think_tokens++;
        }

        n_gen++;
        if (n_gen == max_tokens) break;
        if (callback("", 0, user_data)) {
            aborted = true;
            break;
        }
        struct llama_batch batch = llama_batch_get_one(&token, 1);
        if (llama_decode(handle->ctx, batch) != 0) {
            llama_sampler_free(sampler);
            return -4;
        }
    }

    llama_sampler_free(sampler);

    if (stats != NULL) {
        const int64_t t_end           = llama_time_us();
        stats->prompt_tokens          = n_prompt;
        stats->gen_tokens             = n_gen;
        stats->prompt_ms              = (int32_t)((t_gen_start - t_prompt_start) / 1000);
        stats->gen_ms                 = (int32_t)((t_end - t_gen_start) / 1000);
        stats->length_limited         = length_limited || n_gen >= max_tokens;
        stats->aborted                = aborted ? 1 : 0;
        stats->think_budget_triggered = budget_triggered ? 1 : 0;
    }
    return 0;
}
