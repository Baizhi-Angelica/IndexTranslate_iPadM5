// 从仓库根目录用 b12397 的 ggml 头文件和库运行，无需 GGUF 权重。
// cc -ISources/MT -I<ggml/include> tools/test_kv_layout.c Sources/MT/ITXKVLayout.c -L<lib> -lggml-base -o test-kv
#include "ITXLlama.h"
#include "gguf.h"
#include <assert.h>
#include <stdio.h>
#include <unistd.h>
#include <stdlib.h>

static itx_kv_layout read_fixture(struct gguf_context *meta) {
    char path[] = "./kv-test-XXXXXX";
    int fd = mkstemp(path);
    assert(fd >= 0);
    close(fd);
    assert(gguf_write_to_file(meta, path, true));
    itx_kv_layout layout = itx_read_kv_layout(path);
    unlink(path);
    return layout;
}

int main(void) {
    struct gguf_context *meta = gguf_init_empty();
    gguf_set_val_str(meta, "general.architecture", "qwen35");
    gguf_set_val_u32(meta, "qwen35.context_length", 262144);
    gguf_set_val_u32(meta, "qwen35.block_count", 24);
    gguf_set_val_u32(meta, "qwen35.attention.head_count", 8);
    gguf_set_val_u32(meta, "qwen35.attention.head_count_kv", 2);
    gguf_set_val_u32(meta, "qwen35.attention.key_length", 256);
    gguf_set_val_u32(meta, "qwen35.attention.value_length", 256);

    itx_kv_layout layout = read_fixture(meta);
    assert(layout.trained_context == 262144);
    assert(layout.f16_bytes_per_token == 12288);
    assert(layout.q8_bytes_per_token == 6528);
    assert(layout.f16_bytes_per_token * 131072 == 1536ULL * 1048576);
    assert(layout.q8_bytes_per_token * 131072 == 816ULL * 1048576);

    gguf_set_val_u32(meta, "qwen35.full_attention_interval", 2);
    assert(read_fixture(meta).f16_bytes_per_token == 24576);
    int8_t recurrent[24];
    for (int i = 0; i < 24; i++) recurrent[i] = (i + 1) % 4 != 0;
    gguf_set_arr_data(meta, "qwen35.attention.recurrent_layers", GGUF_TYPE_BOOL, recurrent, 24);
    assert(read_fixture(meta).f16_bytes_per_token == 12288);
    gguf_set_val_str(meta, "general.architecture", "unknown");
    assert(read_fixture(meta).f16_bytes_per_token == 0);
    gguf_free(meta);
    puts("KV layout checks passed");
}
